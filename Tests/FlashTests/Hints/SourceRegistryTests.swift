import AppKit
import FlashCore
import FlashProviders
import XCTest

@testable import flash

final class SourceRegistryTests: XCTestCase {
  func testRefreshOnlyInstantiatesSourcesWhoseActivationPolicyMatches() throws {
    let app = try XCTUnwrap(
      NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
    let bundleID = try XCTUnwrap(app.bundleIdentifier)
    var alwaysCreated = 0
    var matchedCreated = 0
    var unmatchedCreated = 0

    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "always", activationPolicy: .always) {
          alwaysCreated += 1
          return StubSource(identifier: "always")
        },
        SourceDescriptor(identifier: "matched", activationPolicy: .bundleIDs([bundleID])) {
          matchedCreated += 1
          return StubSource(identifier: "matched")
        },
        SourceDescriptor(
          identifier: "unmatched",
          activationPolicy: .bundleIDs(["invalid.bundle"])
        ) {
          unmatchedCreated += 1
          return StubSource(identifier: "unmatched")
        },
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [app])

    XCTAssertNotNil(registry.source(identifier: "always"))
    XCTAssertNotNil(registry.source(identifier: "matched"))
    XCTAssertNil(registry.source(identifier: "unmatched"))
    XCTAssertEqual(alwaysCreated, 1)
    XCTAssertEqual(matchedCreated, 1)
    XCTAssertEqual(unmatchedCreated, 0)
  }

  func testCandidatesOnlyQueriesActiveSources() throws {
    let app = try XCTUnwrap(
      NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
    let bundleID = try XCTUnwrap(app.bundleIdentifier)
    var activeOpenCalls = 0
    var inactiveOpenCalls = 0

    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "active", activationPolicy: .bundleIDs([bundleID])) {
          StubSource(identifier: "active", capabilities: [.candidates]) { scope in
            activeOpenCalls += 1
            return [
              Candidate(
                kind: .app,
                sourceID: "active",
                source: "active",
                pid: nil,
                title: "\(scope)",
                subtitle: "source",
                bundleIdentifier: "",
                url: nil)
            ]
          }
        },
        SourceDescriptor(
          identifier: "inactive",
          activationPolicy: .bundleIDs(["invalid.bundle"])
        ) {
          StubSource(identifier: "inactive", capabilities: [.candidates]) { _ in
            inactiveOpenCalls += 1
            return []
          }
        },
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [app])

    let items = registry.synchronousCandidates(scope: .running)

    XCTAssertEqual(items.map(\.sourceID), ["active"])
    XCTAssertEqual(activeOpenCalls, 1)
    XCTAssertEqual(inactiveOpenCalls, 0)
  }

  func testCandidateHotPathUsesWorkspaceMaintainedRunningApplicationsSnapshot() throws {
    let app = try XCTUnwrap(
      NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
    let bundleID = try XCTUnwrap(app.bundleIdentifier)
    var candidateCalls = 0

    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "dynamic", activationPolicy: .bundleIDs([bundleID])) {
          StubSource(identifier: "dynamic", capabilities: [.candidates]) { _ in
            candidateCalls += 1
            return [
              Candidate(
                kind: .app,
                sourceID: "dynamic",
                source: "dynamic",
                pid: app.processIdentifier,
                title: "Dynamic",
                subtitle: "source",
                bundleIdentifier: bundleID,
                url: nil)
            ]
          }
        }
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      runningApplicationsProvider: { [app] })

    XCTAssertNil(registry.source(identifier: "dynamic"))

    let coldItems = registry.synchronousCandidates(scope: .running)
    XCTAssertTrue(coldItems.isEmpty)
    XCTAssertEqual(candidateCalls, 0)

    registry.refreshRunningApplications()
    let refreshedItems = registry.synchronousCandidates(scope: .running)

    XCTAssertEqual(refreshedItems.map(\.sourceID), ["dynamic"])
    XCTAssertEqual(candidateCalls, 1)
  }

  func testScheduledRunningApplicationsRefreshRunsOffMainAndCoalesces() throws {
    let app = try XCTUnwrap(
      NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
    let bundleID = try XCTUnwrap(app.bundleIdentifier)
    let lock = NSLock()
    var providerCalls = 0
    var providerRanOnMain = false
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "dynamic", activationPolicy: .bundleIDs([bundleID])) {
          StubSource(identifier: "dynamic", capabilities: [.candidates]) { _ in [] }
        }
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      runningApplicationsProvider: {
        lock.lock()
        providerCalls += 1
        let first = providerCalls == 1
        providerRanOnMain = providerRanOnMain || Thread.isMainThread
        lock.unlock()
        if first {
          entered.signal()
          release.wait()
        }
        return [app]
      })

    registry.scheduleRunningApplicationsRefresh()
    XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
    // One refresh is running; these three share the single follow-up.
    registry.scheduleRunningApplicationsRefresh()
    registry.scheduleRunningApplicationsRefresh()
    registry.scheduleRunningApplicationsRefresh()
    release.signal()

    let refreshed = expectation(description: "refreshed")
    func poll() {
      lock.lock()
      let calls = providerCalls
      lock.unlock()
      if calls >= 2, registry.source(identifier: "dynamic") != nil {
        refreshed.fulfill()
      } else {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01, execute: poll)
      }
    }
    poll()
    wait(for: [refreshed], timeout: 2)
    Thread.sleep(forTimeInterval: 0.05)
    lock.lock()
    XCTAssertEqual(providerCalls, 2)
    XCTAssertFalse(providerRanOnMain)
    lock.unlock()
  }

  func testCoreAppCandidatesOnlyQueryCoreAppSource() {
    var appCalls = 0
    var pluginCalls = 0
    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "core.apps", activationPolicy: .always) {
          StubSource(identifier: "core.apps", capabilities: [.candidates]) { _ in
            appCalls += 1
            return [
              Candidate(
                kind: .app, sourceID: "core.apps", source: "core.apps",
                pid: nil, title: "Finder", subtitle: "app",
                bundleIdentifier: "com.apple.finder", url: nil)
            ]
          }
        }
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: {
        [
          StubSource(identifier: "plugin:tabs", capabilities: [.candidates]) { _ in
            pluginCalls += 1
            return [
              Candidate(
                kind: .plugin("browser_tab"), sourceID: "plugin:tabs",
                source: "tabs", pid: nil, title: "Tab", subtitle: "tab",
                bundleIdentifier: "", url: nil)
            ]
          }
        ]
      })

    let items = registry.coreAppCandidates(scope: .all)

    XCTAssertEqual(items.map(\.sourceID), ["core.apps"])
    XCTAssertEqual(appCalls, 1)
    XCTAssertEqual(pluginCalls, 0)
  }

  func testCandidatesGatherAllSynchronousSourcesWithoutPullingSnapshots() {
    var snapshotCalls = 0
    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "core.apps", activationPolicy: .always) {
          StubSource(
            identifier: "core.apps",
            capabilities: [.candidates],
            candidatesHandler: { _ in
              [
                Candidate(
                  kind: .app, sourceID: "core.apps", source: "core.apps",
                  pid: nil, title: "Finder", subtitle: "app",
                  bundleIdentifier: "com.apple.finder", url: nil)
              ]
            },
            snapshotHandler: { done in
              snapshotCalls += 1
              done([])
            })
        },
        SourceDescriptor(identifier: "native.tabs", activationPolicy: .always) {
          StubSource(
            identifier: "native.tabs",
            capabilities: [.candidates],
            candidatesHandler: { _ in
              [
                Candidate(
                  kind: .plugin("browser_tab"),
                  sourceID: "native.tabs",
                  source: "tabs",
                  pid: nil, title: "Native Tab", subtitle: "tab",
                  bundleIdentifier: "", url: nil)
              ]
            },
            snapshotHandler: { done in
              snapshotCalls += 1
              done([])
            })
        },
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: {
        [
          StubSource(
            identifier: "plugin:reference",
            capabilities: [.candidates],
            candidatesHandler: { _ in
              [
                Candidate(
                  kind: .plugin("emoji"),
                  sourceID: "plugin:reference",
                  source: "emoji",
                  pid: nil,
                  title: "sparkles",
                  subtitle: "emoji",
                  bundleIdentifier: "",
                  url: nil)
              ]
            },
            snapshotHandler: { done in
              snapshotCalls += 1
              done([])
            })
        ]
      })

    let ids = registry.synchronousCandidates(scope: .all).map(\.sourceID).sorted()
    XCTAssertEqual(ids, ["core.apps", "native.tabs"])
    XCTAssertEqual(snapshotCalls, 0)
  }

  func testRegisteredCandidateSourceLabelsUseDeclarations() {
    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "core.apps", activationPolicy: .always) {
          StubSource(
            identifier: "core.apps",
            capabilities: [.candidates],
            candidateSourceLabels: ["apps"])
        }
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: {
        [
          StubSource(
            identifier: "plugin:firefox",
            capabilities: [.candidates],
            candidateSourceLabels: ["firefox.tabs"])
        ]
      })

    XCTAssertEqual(
      registry.registeredResourceTypeProviders().map {
        "\($0.type):\($0.providers.joined(separator: ","))"
      }, ["apps:", "tabs:firefox"])
    XCTAssertEqual(
      registry.resourceTypesBySource(), ["apps": "apps", "firefox.tabs": "tabs"])
  }

  func testRegisteredCandidateSourceDescriptorsUseDeclarations() {
    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "core.apps", activationPolicy: .always) {
          StubSource(
            identifier: "core.apps",
            capabilities: [.candidates],
            candidateSourceDescriptors: [
              CandidateSourceDescriptor(name: "core.apps", type: "apps", kind: .locations)
            ])
        }
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: {
        [
          StubSource(
            identifier: "plugin:tmux",
            capabilities: [.candidates],
            candidateSourceDescriptors: [
              CandidateSourceDescriptor(name: "tmux.windows", type: "terminals", kind: .locations)
            ])
        ]
      })

    XCTAssertEqual(
      registry.registeredCandidateSourceDescriptors(),
      [
        CandidateSourceDescriptor(name: "core.apps", type: "apps", kind: .locations),
        CandidateSourceDescriptor(name: "tmux.windows", type: "terminals", kind: .locations),
      ])
  }

  func testHintProviderPlanPreparesAXFallbackBehindDynamicVolatileProvider() throws {
    let app = try XCTUnwrap(
      NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
    let bundleID = try XCTUnwrap(app.bundleIdentifier)
    let context = AppContext(
      bundleIdentifier: bundleID,
      processID: app.processIdentifier,
      runningApp: app,
      frontWindowFrame: .zero,
      allScreensFrame: .zero)
    let tmux = StubSource(
      identifier: "plugin:tmux",
      priority: 20,
      capabilities: [.jumpTargets],
      readinessPolicy: .volatile,
      fallsBackOnEmptyDiscovery: true,
      supportsHandler: { _ in true })
    let accessibility = StubSource(
      identifier: "accessibility",
      priority: 10,
      capabilities: [.jumpTargets],
      readinessPolicy: .continuous,
      supportsHandler: { _ in true })
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [app],
      pluginSourcesProvider: { [tmux, accessibility] })

    let plan = registry.hintProviderPlan(for: context)

    XCTAssertEqual(plan.activationProviders.map(\.identifier), ["plugin:tmux", "accessibility"])
    XCTAssertEqual(plan.uncachedProviders.map(\.identifier), ["plugin:tmux"])
    XCTAssertEqual(plan.preparedProviders.map(\.identifier), ["accessibility"])
    XCTAssertTrue(plan.fallbackProviders.isEmpty)
  }

  func testHintProviderPlanKeepsOCRProviderInFallbackProvidersAndExcludesFromPreparedProviders()
    throws
  {
    let app = try XCTUnwrap(
      NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
    let context = AppContext(
      bundleIdentifier: "com.example.CanvasApp",
      processID: app.processIdentifier,
      runningApp: app,
      frontWindowFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
      allScreensFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
      activeWindowNumber: 99)
    let tmux = StubSource(
      identifier: "plugin:tmux",
      priority: 20,
      capabilities: [.jumpTargets],
      readinessPolicy: .volatile,
      fallsBackOnEmptyDiscovery: true,
      supportsHandler: { _ in true })
    let ocr = OCRHintSource(
      isEnabled: true,
      permissionCheck: { true },
      secureInputCheck: { false })
    let registry = SourceRegistry(
      isTerminalEmulator: { _ in false },
      runningApplications: [app],
      pluginSourcesProvider: { [tmux] },
      ocrSource: ocr)

    XCTAssertTrue(registry.ocrSource === ocr)

    let plan = registry.hintProviderPlan(for: context)
    XCTAssertEqual(
      plan.activationProviders.map(\.identifier), ["plugin:tmux", "accessibility", "ocr"])
    XCTAssertEqual(plan.uncachedProviders.map(\.identifier), ["plugin:tmux"])
    XCTAssertEqual(plan.preparedProviders.map(\.identifier), ["accessibility"])
    XCTAssertEqual(plan.fallbackProviders.map(\.identifier), ["ocr"])

    // Sensitive apps (e.g. loginwindow, password managers) never include OCR in fallbackProviders.
    let sensitiveContext = AppContext(
      bundleIdentifier: "com.apple.loginwindow",
      processID: app.processIdentifier,
      runningApp: app,
      frontWindowFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
      allScreensFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
      activeWindowNumber: 99)
    XCTAssertTrue(registry.hintProviderPlan(for: sensitiveContext).fallbackProviders.isEmpty)

    // An authoritative higher-priority provider still stops the chain before AX and OCR.
    let authoritative = StubSource(
      identifier: "plugin:authoritative",
      priority: 30,
      capabilities: [.jumpTargets],
      readinessPolicy: .volatile,
      fallsBackOnEmptyDiscovery: false,
      supportsHandler: { _ in true })
    let gatedRegistry = SourceRegistry(
      isTerminalEmulator: { _ in false },
      runningApplications: [app],
      pluginSourcesProvider: { [authoritative, tmux] },
      ocrSource: ocr)
    let gatedPlan = gatedRegistry.hintProviderPlan(for: context)
    XCTAssertEqual(gatedPlan.activationProviders.map(\.identifier), ["plugin:authoritative"])
    XCTAssertEqual(gatedPlan.uncachedProviders.map(\.identifier), ["plugin:authoritative"])
    XCTAssertTrue(gatedPlan.preparedProviders.isEmpty)
    XCTAssertTrue(gatedPlan.fallbackProviders.isEmpty)
  }

  func testHintDiscoveryFallsBackAfterExplicitEmptyAndStopsAtFirstTargets() throws {
    let app = try XCTUnwrap(
      NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
    let bundleID = try XCTUnwrap(app.bundleIdentifier)
    let context = AppContext(
      bundleIdentifier: bundleID,
      processID: app.processIdentifier,
      runningApp: app,
      frontWindowFrame: .zero,
      allScreensFrame: .zero)
    var tmuxCalls = 0
    var accessibilityCalls = 0
    let tmux = StubSource(
      identifier: "plugin:tmux",
      priority: 20,
      capabilities: [.jumpTargets],
      readinessPolicy: .volatile,
      fallsBackOnEmptyDiscovery: true,
      supportsHandler: { _ in true },
      discoverHandler: { _ in
        tmuxCalls += 1
        return []
      })
    let accessibility = StubSource(
      identifier: "accessibility",
      priority: 10,
      capabilities: [.jumpTargets],
      readinessPolicy: .continuous,
      supportsHandler: { _ in true },
      discoverHandler: { context in
        accessibilityCalls += 1
        return [
          JumpTarget(
            id: "button",
            frame: CGRect(x: 10, y: 10, width: 20, height: 20),
            pid: context.processID,
            providerID: "accessibility")
        ]
      })

    let collection = AppMonitor.collectFocusedTargets(
      context: context,
      providers: [tmux, accessibility])

    XCTAssertEqual(tmuxCalls, 1)
    XCTAssertEqual(accessibilityCalls, 1)
    XCTAssertEqual(
      collection.attemptedProviders.map(\.identifier), ["plugin:tmux", "accessibility"])
    XCTAssertEqual(collection.targets.map(\.target.id), ["button"])
    XCTAssertFalse(collection.allowsFallback)
  }

  /// An activation asks a provider that answers later without holding the
  /// queue: other work runs while the answer is out, and the chain goes on,
  /// on the queue, once it is in.
  func testADeferredProviderIsAskedWithoutHoldingTheQueue() throws {
    let context = try chainContext()
    let queue = DispatchQueue(label: "flash.tests.hint-chain")
    let tmux = DeferredStubSource(
      identifier: "plugin:tmux", priority: 20, capabilities: [.jumpTargets],
      readinessPolicy: .volatile, fallsBackOnEmptyDiscovery: true,
      supportsHandler: { _ in true },
      discoverHandler: { _ in
        XCTFail("a deferred provider is never asked to block")
        return []
      })
    let accessibility = StubSource(
      identifier: "accessibility", priority: 10, capabilities: [.jumpTargets],
      readinessPolicy: .continuous, supportsHandler: { _ in true },
      discoverHandler: { context in
        dispatchPrecondition(condition: .onQueue(queue))
        return [Self.button(pid: context.processID)]
      })

    let collected = expectation(description: "the chain completes")
    var collection: AppMonitor.FocusedTargetCollection?
    queue.async {
      AppMonitor.collectFocusedTargets(
        context: context, providers: [tmux, accessibility], on: queue
      ) { result in
        dispatchPrecondition(condition: .onQueue(queue))
        collection = result
        collected.fulfill()
      }
    }
    // The queue is free while the plugin's answer is out.
    let ranMeanwhile = expectation(description: "other work runs on the queue")
    queue.async {
      XCTAssertTrue(tmux.isPending)
      XCTAssertNil(collection)
      ranMeanwhile.fulfill()
    }
    wait(for: [ranMeanwhile], timeout: 2)

    // The answer arrives on another queue: an explicit empty falls through.
    DispatchQueue.global().async { tmux.answer([]) }
    wait(for: [collected], timeout: 2)
    let result = try XCTUnwrap(queue.sync { collection })
    XCTAssertEqual(tmux.asked, 1)
    XCTAssertEqual(result.attemptedProviders.map(\.identifier), ["plugin:tmux", "accessibility"])
    XCTAssertEqual(result.targets.map(\.target.id), ["button"])
    XCTAssertEqual(result.targets.map(\.providerOrder), [1])
    XCTAssertFalse(result.allowsFallback)
  }

  /// The deferred chain decides what the waiting one decides: the first
  /// provider with targets owns the context, an authoritative empty ends
  /// it, and a chain that only declined allows the fallback.
  func testTheDeferredChainDecidesWhatTheWaitingChainDecides() throws {
    let context = try chainContext()
    let queue = DispatchQueue(label: "flash.tests.hint-chain")
    func deferred(fallsBack: Bool) -> DeferredStubSource {
      DeferredStubSource(
        identifier: "plugin:tmux", priority: 20, capabilities: [.jumpTargets],
        readinessPolicy: .volatile, fallsBackOnEmptyDiscovery: fallsBack,
        supportsHandler: { _ in true })
    }
    var accessibilityCalls = 0
    let accessibility = StubSource(
      identifier: "accessibility", priority: 10, capabilities: [.jumpTargets],
      readinessPolicy: .continuous, supportsHandler: { _ in true },
      discoverHandler: { context in
        accessibilityCalls += 1
        return [Self.button(pid: context.processID)]
      })
    func collect(
      _ providers: [FlashSource], answering tmux: DeferredStubSource, _ targets: [JumpTarget]
    )
      -> AppMonitor.FocusedTargetCollection?
    {
      let collected = expectation(description: "the chain completes")
      var collection: AppMonitor.FocusedTargetCollection?
      queue.async {
        AppMonitor.collectFocusedTargets(context: context, providers: providers, on: queue) {
          collection = $0
          collected.fulfill()
        }
      }
      queue.sync {}
      tmux.answer(targets)
      wait(for: [collected], timeout: 2)
      return queue.sync { collection }
    }

    // Targets: the plugin owns the context and nothing else is asked.
    var tmux = deferred(fallsBack: true)
    let pane = JumpTarget(
      id: "pane", frame: CGRect(x: 0, y: 0, width: 10, height: 10), pid: context.processID,
      providerID: "plugin:tmux")
    var result = try XCTUnwrap(collect([tmux, accessibility], answering: tmux, [pane]))
    XCTAssertEqual(result.targets.map(\.target.id), ["pane"])
    XCTAssertEqual(result.attemptedProviders.map(\.identifier), ["plugin:tmux"])
    XCTAssertFalse(result.allowsFallback)
    XCTAssertEqual(accessibilityCalls, 0)

    // An authoritative empty ends the chain.
    tmux = deferred(fallsBack: false)
    result = try XCTUnwrap(collect([tmux, accessibility], answering: tmux, []))
    XCTAssertTrue(result.targets.isEmpty)
    XCTAssertEqual(result.attemptedProviders.map(\.identifier), ["plugin:tmux"])
    XCTAssertFalse(result.allowsFallback)
    XCTAssertEqual(accessibilityCalls, 0)

    // Alone and declining, it leaves the fallback to the caller.
    tmux = deferred(fallsBack: true)
    result = try XCTUnwrap(collect([tmux], answering: tmux, []))
    XCTAssertTrue(result.targets.isEmpty)
    XCTAssertTrue(result.allowsFallback)

    // Without a deferred provider the chain completes before it returns.
    var immediate: AppMonitor.FocusedTargetCollection?
    queue.sync {
      AppMonitor.collectFocusedTargets(context: context, providers: [accessibility], on: queue) {
        immediate = $0
      }
    }
    XCTAssertEqual(immediate?.targets.map(\.target.id), ["button"])
    XCTAssertEqual(accessibilityCalls, 1)
  }

  private func chainContext() throws -> AppContext {
    let app = try XCTUnwrap(
      NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
    return AppContext(
      bundleIdentifier: try XCTUnwrap(app.bundleIdentifier),
      processID: app.processIdentifier,
      runningApp: app,
      frontWindowFrame: .zero,
      allScreensFrame: .zero)
  }

  private static func button(pid: pid_t) -> JumpTarget {
    JumpTarget(
      id: "button", frame: CGRect(x: 10, y: 10, width: 20, height: 20), pid: pid,
      providerID: "accessibility")
  }

  func testCurrentLocationPrefersCurrentLocationCandidateForFocusedPID() throws {
    let resolved = expectation(description: "current plugin location")
    let app = try XCTUnwrap(
      NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
    let bundleID = try XCTUnwrap(app.bundleIdentifier)
    let context = AppContext(
      bundleIdentifier: bundleID,
      processID: app.processIdentifier,
      runningApp: app,
      frontWindowFrame: .zero,
      allScreensFrame: .zero)
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [app],
      pluginSourcesProvider: {
        [
          StubSource(
            identifier: "plugin:locations",
            capabilities: [.candidates],
            candidateSourceDescriptors: [
              CandidateSourceDescriptor(name: "locations.items", type: "items", kind: .locations)
            ],
            candidatesHandler: { _ in
              [
                Candidate(
                  kind: .plugin("item"),
                  sourceID: "plugin:locations",
                  source: "locations.items",
                  pid: app.processIdentifier,
                  title: "Background",
                  isLocation: true),
                Candidate(
                  kind: .plugin("item"),
                  sourceID: "plugin:locations",
                  source: "locations.items",
                  pid: app.processIdentifier,
                  title: "Current",
                  isLocation: true,
                  isCurrentLocation: true),
              ]
            })
        ]
      })

    let candidates = registry.snapshotCandidates(scope: .all)
    XCTAssertEqual(
      registry.currentLocation(in: context, candidates: candidates)?.title,
      "Current")
    resolved.fulfill()
    wait(for: [resolved], timeout: 1)
  }

  func testCurrentLocationFallsBackToFocusedAppCandidate() throws {
    let app = try XCTUnwrap(
      NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
    let bundleID = try XCTUnwrap(app.bundleIdentifier)
    let context = AppContext(
      bundleIdentifier: bundleID,
      processID: app.processIdentifier,
      runningApp: app,
      frontWindowFrame: .zero,
      allScreensFrame: .zero)
    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "core.apps", activationPolicy: .always) {
          ApplicationSource()
        }
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [app])

    let current = registry.currentLocation(
      in: context,
      candidates: registry.synchronousCandidates(scope: .all))

    XCTAssertEqual(current?.kind, .app)
    XCTAssertEqual(current?.pid, app.processIdentifier)
  }

  func testCurrentLocationSkipsDocumentURLForUnambiguousAppCandidate() throws {
    let app = try XCTUnwrap(
      NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
    let bundleID = try XCTUnwrap(app.bundleIdentifier)
    let context = AppContext(
      bundleIdentifier: bundleID,
      processID: app.processIdentifier,
      runningApp: app,
      frontWindowFrame: .zero,
      allScreensFrame: .zero)
    var documentURLCalls = 0
    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "core.apps", activationPolicy: .always) {
          ApplicationSource()
        },
        SourceDescriptor(identifier: "document", activationPolicy: .always) {
          StubSource(
            identifier: "document",
            capabilities: [.jumpTargets, .documentURL],
            supportsHandler: { $0.processID == app.processIdentifier },
            documentURLHandler: { _ in
              documentURLCalls += 1
              return nil
            })
        },
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [app])

    let current = registry.currentLocation(
      in: context,
      candidates: registry.synchronousCandidates(scope: .all))

    XCTAssertEqual(current?.kind, .app)
    XCTAssertEqual(current?.pid, app.processIdentifier)
    XCTAssertEqual(documentURLCalls, 0)
  }

  func testPluginSubsourceIdentifierRoutesToOwningPluginSource() {
    let plugin = StubSource(identifier: "plugin:projects", capabilities: [.candidates])
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: { [plugin] })

    XCTAssertTrue(registry.source(identifier: "plugin:projects.locations") === plugin)
  }

  func testCandidateMatchingSubsourceIdentifierUsesOwningPluginSource() {
    let resolved = expectation(description: "plugin subsource")
    let project = Candidate(
      kind: .plugin("project"),
      sourceID: "plugin:projects.locations",
      source: "projects.locations",
      title: "General",
      subtitle: "Project location",
      isLocation: true)
    let plugin = StubSource(
      identifier: "plugin:projects",
      capabilities: [.candidates, .appActivation],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(name: "projects.locations", type: "locations", kind: .locations)
      ],
      candidatesHandler: { _ in [project] },
      matchHandler: { target in
        project.title.localizedCaseInsensitiveContains(target) ? project : nil
      })
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: { [plugin] })

    registry.resolveCandidate(
      matching: "general",
      sourceID: "plugin:projects.locations"
    ) { match in
      XCTAssertEqual(match?.sourceID, "plugin:projects.locations")
      XCTAssertEqual(match?.source, "projects.locations")
      resolved.fulfill()
    }
    wait(for: [resolved], timeout: 1)
  }

  func testRestoreNavigationRoutesByRegisteredSchemeInPriorityOrder() {
    let url = URL(string: "tmux://window/scratch:2")!
    let expectation = expectation(description: "restore")
    var lowCalls = 0
    var highCalls = 0
    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "low", activationPolicy: .always) {
          StubSource(
            identifier: "low",
            priority: 10,
            capabilities: [.navigationRoutes],
            navigationSchemes: ["tmux"],
            restoreHandler: { _ in
              lowCalls += 1
              return .performed(pid: 12)
            })
        },
        SourceDescriptor(identifier: "high", activationPolicy: .always) {
          StubSource(
            identifier: "high",
            priority: 20,
            capabilities: [.navigationRoutes],
            navigationSchemes: ["tmux"],
            restoreHandler: { restoredURL in
              highCalls += 1
              XCTAssertEqual(restoredURL, url)
              return .unhandled
            })
        },
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [])

    XCTAssertTrue(registry.canRestoreNavigation(to: url))
    registry.restoreNavigation(to: url) { result in
      XCTAssertEqual(result.disposition, .performed)
      XCTAssertEqual(result.targetPID, 12)
      expectation.fulfill()
    }

    wait(for: [expectation], timeout: 1)
    XCTAssertEqual(highCalls, 1)
    XCTAssertEqual(lowCalls, 1)
  }

  // Regression: app open --name=<app> used to type a text-insertion candidate
  // into the focused field when a higher-priority plugin substring-matched
  // the name (originally a copied "…slack.com…" clipboard URL; a row with a
  // host effect, an emoji here, is what remains). `app open` must resolve
  // the real app first.
  func testCandidateMatchingPrefersAppSourceOverHigherPriorityInsertTextShadow() {
    let resolved = expectation(description: "app source")
    let slackApp = Candidate(
      kind: .app, sourceID: "core.apps", source: "core.apps", pid: nil,
      title: "Slack", subtitle: "app",
      bundleIdentifier: "com.tinyspeck.slackmacgap", url: nil)
    let emojiShadow = Candidate(
      kind: .plugin("emoji"), sourceID: "plugin:reference",
      source: "emoji", pid: nil,
      title: "slack key cap",
      subtitle: "emoji", bundleIdentifier: "", url: nil, effect: .insertText("#️⃣"))

    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "core.apps", activationPolicy: .always) {
          StubSource(
            identifier: "core.apps", priority: 0, capabilities: [.appActivation],
            matchHandler: { target in
              "Slack".localizedCaseInsensitiveContains(target) ? slackApp : nil
            })
        },
        SourceDescriptor(identifier: "plugin:reference", activationPolicy: .always) {
          StubSource(
            identifier: "plugin:reference", priority: 100, capabilities: [.appActivation],
            matchHandler: { target in
              emojiShadow.title.localizedCaseInsensitiveContains(target) ? emojiShadow : nil
            })
        },
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [])

    registry.resolveCandidate(matching: "Slack") { match in
      XCTAssertEqual(match?.sourceID, "core.apps")
      XCTAssertEqual(match?.kind, .app)
      XCTAssertNil(match?.effect)
      resolved.fulfill()
    }
    wait(for: [resolved], timeout: 1)
  }

  // `app open` falls back to plugin sources for non-app names (e.g. a tmux
  // window), but a text-insertion candidate is never an activation target —
  // even when it is the only substring match, the resolver returns nil rather
  // than typing it.
  func testCandidateMatchingSkipsInsertTextAndFallsBackToActivatablePlugin() {
    let skipped = expectation(description: "insert text skipped")
    let resolved = expectation(description: "activatable fallback")
    let tmuxWindow = Candidate(
      kind: .plugin("tmux"), sourceID: "plugin:tmux", source: "tmux", pid: 42,
      title: "editor", subtitle: "tmux", bundleIdentifier: "", url: nil)
    let emojiEntry = Candidate(
      kind: .plugin("emoji"), sourceID: "plugin:reference",
      source: "emoji", pid: nil, title: "editor pencil", subtitle: "emoji",
      bundleIdentifier: "", url: nil, effect: .insertText("✏️"))

    func makeRegistry(includeActivatablePlugin: Bool) -> SourceRegistry {
      var descriptors: [SourceDescriptor] = [
        SourceDescriptor(identifier: "core.apps", activationPolicy: .always) {
          StubSource(identifier: "core.apps", priority: 0, capabilities: [.appActivation])
        },
        SourceDescriptor(identifier: "plugin:reference", activationPolicy: .always) {
          StubSource(
            identifier: "plugin:reference", priority: 100, capabilities: [.appActivation],
            matchHandler: { target in
              emojiEntry.title.localizedCaseInsensitiveContains(target) ? emojiEntry : nil
            })
        },
      ]
      if includeActivatablePlugin {
        descriptors.append(
          SourceDescriptor(identifier: "plugin:tmux", activationPolicy: .always) {
            StubSource(
              identifier: "plugin:tmux", priority: 50, capabilities: [.appActivation],
              matchHandler: { target in
                tmuxWindow.title.localizedCaseInsensitiveContains(target) ? tmuxWindow : nil
              })
          })
      }
      return SourceRegistry(
        descriptors: descriptors, isTerminalEmulator: { _ in false }, runningApplications: [])
    }

    // Only the emoji (insert-text) candidate matches → nil, never typed text.
    makeRegistry(includeActivatablePlugin: false).resolveCandidate(matching: "editor") { match in
      XCTAssertNil(match)
      skipped.fulfill()
    }

    // An activatable plugin candidate is still reachable as a fallback.
    makeRegistry(includeActivatablePlugin: true).resolveCandidate(matching: "editor") { match in
      XCTAssertEqual(match?.sourceID, "plugin:tmux")
      XCTAssertNil(match?.effect)
      resolved.fulfill()
    }
    wait(for: [skipped, resolved], timeout: 1)
  }

  func testPluginCandidateQueriesRespectActivationPolicy() throws {
    let app = try XCTUnwrap(
      NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
    let bundleID = try XCTUnwrap(app.bundleIdentifier)
    let active = StubSource(
      identifier: "plugin:active",
      capabilities: [.candidates],
      activationPolicy: .bundleIDs([bundleID]),
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(name: "active.tabs", type: "tabs", kind: .locations)
      ])
    let inactive = StubSource(
      identifier: "plugin:inactive",
      capabilities: [.candidates],
      activationPolicy: .bundleIDs(["invalid.bundle"]),
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(name: "inactive.tabs", type: "tabs", kind: .locations)
      ])
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [app],
      pluginSourcesProvider: { [active, inactive] })

    XCTAssertEqual(registry.locationCandidateSources().map(\.identifier), ["plugin:active"])
    XCTAssertNotNil(registry.source(identifier: "plugin:active"))
    XCTAssertNil(registry.source(identifier: "plugin:inactive"))
  }

  func testInitialCandidateSnapshotSourcesIncludeAllWarmSourcesExceptBangCatalogs() {
    let location = StubSource(
      identifier: "plugin:location",
      capabilities: [.candidates],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(name: "location.windows", type: "windows", kind: .locations)
      ])
    let emojis = StubSource(
      identifier: "plugin:emoji",
      capabilities: [.candidates],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(name: "emojis.glyphs", type: "emojis", kind: .standard)
      ])
    let bangs = StubSource(
      identifier: "plugin:searchproviders",
      capabilities: [.candidates],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(
          name: "searchproviders.bangs", type: "bangs", kind: .standard, defaultPool: false)
      ])
    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "core.apps", activationPolicy: .always) {
          StubSource(
            identifier: "core.apps",
            capabilities: [.candidates],
            candidateSourceDescriptors: [
              CandidateSourceDescriptor(
                name: "core.apps", type: "apps", kind: .locations, priority: .high)
            ])
        }
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: { [bangs, emojis, location] })

    XCTAssertEqual(
      registry.initialCandidateSnapshotSources().map { $0.identifier },
      ["core.apps", "plugin:emoji", "plugin:location"])
  }

  func testScopedOnlyCandidateSourcesReturnBangCatalogsOnly() {
    let bangs = StubSource(
      identifier: "plugin:searchproviders",
      capabilities: [.candidates],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(
          name: "searchproviders.bangs", type: "bangs", kind: .standard, defaultPool: false)
      ])
    let history = StubSource(
      identifier: "plugin:history",
      capabilities: [.candidates],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(name: "firefox.history", type: "history", kind: .standard)
      ])
    let location = StubSource(
      identifier: "plugin:tmux",
      capabilities: [.candidates],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(name: "tmux.windows", type: "terminals", kind: .locations)
      ])
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: { [history, location, bangs] })

    XCTAssertEqual(
      registry.scopedOnlyCandidateSources(matching: .type("bangs")).map(\.identifier),
      ["plugin:searchproviders"])
    XCTAssertEqual(
      registry.scopedOnlyCandidateSources().map(\.identifier),
      ["plugin:searchproviders"])
  }

  func testDefaultPoolLiveCandidateSourcesIncludePerScopeAndExcludePerQuery() {
    let contacts = StubSource(
      identifier: "plugin:contacts",
      capabilities: [.candidates],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(name: "contacts.cards", type: "contacts", live: .perScope)
      ],
      servesLiveCandidates: true,
      liveCandidatesDependOnText: false)
    let menus = StubSource(
      identifier: "plugin:menus",
      capabilities: [.candidates],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(
          name: "menus.items", type: "menus", live: .perScope, defaultPool: false)
      ],
      servesLiveCandidates: true,
      liveCandidatesDependOnText: false)
    let processes = StubSource(
      identifier: "plugin:processes",
      capabilities: [.candidates],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(name: "processes.processes", type: "processes", live: .perScope)
      ],
      servesLiveCandidates: true,
      liveCandidatesDependOnText: false)
    let perQueryPlugin = StubSource(
      identifier: "plugin:remote",
      capabilities: [.candidates],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(name: "remote.items", type: "remote", live: .perQuery)
      ],
      servesLiveCandidates: true,
      liveCandidatesDependOnText: true)
    let windows = WindowListSource(rows: { ([], nil) }, focus: { _ in })
    let registers = RegisterFlashlightSource(registers: { [] })
    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: FileSearchSource.sourceID, activationPolicy: .always) {
          FileSearchSource()
        }
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: { [contacts, menus, processes, perQueryPlugin] },
      registersSource: registers,
      windows: windows)

    // `@menus` and `clipboard.registers` (`defaultPool: false`) are excluded from
    // the bare default pool and queried only when explicitly scoped.
    XCTAssertEqual(
      Set(registry.defaultPoolLiveCandidateSources().map { $0.identifier }),
      Set([
        "core.windows",
        "plugin:contacts", "plugin:processes",
      ]))
    XCTAssertEqual(
      registry.liveCandidateSources(matching: .type("clipboard")).map(\.identifier),
      ["core.registers"])
    XCTAssertEqual(
      registry.liveCandidateSources(matching: .type("menus")).map(\.identifier),
      ["plugin:menus"])
  }

  func testWarmSnapshotIsASynchronousStoreRead() {
    // Warm catalogs are push-published into host memory, so the aggregate
    // snapshot is a plain synchronous read — nothing can stall it and no
    // fan-in deadline exists.
    let first = StubSource(
      identifier: "plugin:a",
      capabilities: [.candidates],
      candidatesHandler: { _ in [Candidate(title: "a")] })
    let second = StubSource(
      identifier: "plugin:z",
      capabilities: [.candidates],
      candidatesHandler: { _ in [Candidate(title: "z")] })
    let empty = StubSource(
      identifier: "plugin:empty",
      capabilities: [.candidates])
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: { [second, empty, first] })

    XCTAssertEqual(
      registry.snapshotCandidates(scope: .all).map(\.title), ["z", "a"])
  }

  func testLocationSnapshotDoesNotPullNonLocationCatalogs() {
    var locationCalls = 0
    var nonLocationCalls = 0
    let location = StubSource(
      identifier: "plugin:tabs",
      capabilities: [.candidates],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(name: "browser.tabs", type: "tabs", kind: .locations)
      ],
      candidatesHandler: { _ in
        locationCalls += 1
        return [
          Candidate(
            kind: .plugin("browser_tab"),
            sourceID: "plugin:tabs",
            source: "browser.tabs",
            title: "Tab",
            isLocation: true)
        ]
      })
    let nonLocation = StubSource(
      identifier: "plugin:history",
      capabilities: [.candidates],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(name: "firefox.history", type: "history")
      ],
      candidatesHandler: { _ in
        nonLocationCalls += 1
        return [Candidate(title: "Visit")]
      })
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: { [nonLocation, location] })

    XCTAssertEqual(
      registry.locationSnapshotCandidates(scope: .all).map(\.title), ["Tab"])
    XCTAssertEqual(locationCalls, 1)
    XCTAssertEqual(nonLocationCalls, 0)
  }

  func testPluginAppOpenOnlyPullsAndSelectsSafeLocationRows() {
    let completion = expectation(description: "safe plugin app open")
    var nonLocationCalls = 0
    let processes = StubSource(
      identifier: "plugin:processes",
      capabilities: [.candidates, .appActivation],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(name: "processes.processes", type: "processes")
      ],
      candidatesHandler: { _ in
        nonLocationCalls += 1
        return [Candidate(title: "bash")]
      })
    let locations = StubSource(
      identifier: "plugin:locations",
      capabilities: [.candidates, .appActivation],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(name: "terminal.windows", type: "windows", kind: .locations)
      ],
      candidatesHandler: { _ in
        return [
          Candidate(
            kind: .plugin("emoji"),
            sourceID: "plugin:locations",
            source: "terminal.windows",
            title: "bash emoji",
            isLocation: true,
            effect: .insertText("😀")),
          Candidate(
            kind: .plugin("terminal_window"),
            sourceID: "plugin:locations",
            source: "terminal.windows",
            title: "bash effect",
            isLocation: true,
            effect: .copyText("unsafe")),
          Candidate(
            kind: .plugin("process"),
            sourceID: "plugin:locations",
            source: "terminal.windows",
            title: "bash process",
            isLocation: false),
          Candidate(
            kind: .plugin("terminal_window"),
            sourceID: "plugin:locations",
            source: "terminal.windows",
            title: "bash window",
            isLocation: true),
        ]
      })
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: { [processes, locations] })

    registry.resolveCandidate(matching: "bash") { candidate in
      XCTAssertEqual(candidate?.title, "bash window")
      completion.fulfill()
    }

    wait(for: [completion], timeout: 1)
    XCTAssertEqual(nonLocationCalls, 0)
  }

  // `app open --name=<text>` ranks the plugin location pool with the
  // flashlight scorer: an exact window title from a lower-priority source
  // beats a heavier source whose row merely contains the text, and the
  // winner is not whichever source answered first with a substring.
  func testAppOpenNameResolutionPicksTheBestRankedPluginLocation() {
    let completion = expectation(description: "ranked plugin app open")
    let tmux = StubSource(
      identifier: "plugin:tmux",
      priority: 100,
      capabilities: [.candidates, .appActivation],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(
          name: "tmux.windows", type: "terminals", kind: .locations, priority: .important)
      ],
      candidatesHandler: { _ in
        [
          Candidate(
            kind: .plugin("tmux_window"),
            sourceID: "plugin:tmux",
            source: "tmux.windows",
            pid: 42,
            title: "flash",
            subtitle: "scratch:2 · zsh · ~/workspace/flash-extract-tools",
            isLocation: true)
        ]
      })
    let browsers = StubSource(
      identifier: "plugin:browsers",
      priority: 10,
      capabilities: [.candidates, .appActivation],
      candidateSourceDescriptors: [
        CandidateSourceDescriptor(
          name: "firefox.tabs", type: "tabs", kind: .locations, priority: .high)
      ],
      candidatesHandler: { _ in
        [
          Candidate(
            kind: .plugin("browser_tab"),
            sourceID: "plugin:browsers",
            source: "firefox.tabs",
            pid: 43,
            title: "Extract",
            url: URL(string: "https://analytics.example.test/extract"),
            isLocation: true)
        ]
      })
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: { [tmux, browsers] })

    registry.resolveCandidate(matching: "extract") { candidate in
      XCTAssertEqual(candidate?.title, "Extract")
      XCTAssertEqual(candidate?.sourceID, "plugin:browsers")
      completion.fulfill()
    }

    wait(for: [completion], timeout: 1)
  }

  func testQueryEvaluatorsAreAdditivePriorityOrderedAndDuplicateSafe() {
    let completion = expectation(description: "query evaluation")
    let lowCandidate = Candidate(title: "low")
    let highCandidate = Candidate(title: "high")
    let low = StubSource(
      identifier: "plugin:low",
      queryEvaluationPriority: 10,
      queryEvaluationSurfaces: [.flashlight],
      queryEvaluationHandler: { request, done in
        XCTAssertEqual(request.text, "1+1")
        done([lowCandidate])
      })
    let high = StubSource(
      identifier: "plugin:high",
      queryEvaluationPriority: 20,
      queryEvaluationSurfaces: [.flashlight],
      queryEvaluationHandler: { _, done in
        done([highCandidate])
        done([Candidate(title: "duplicate callback")])
      })
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: { [low, high] })

    registry.evaluateQuery(
      QueryEvaluationRequest(surface: .flashlight, text: "1+1")
    ) { candidates in
      XCTAssertEqual(candidates.map(\.title), ["high", "low"])
      completion.fulfill()
    }

    wait(for: [completion], timeout: 1)
  }

  func testExclusiveQueryPrefixRoutesOnlyToDeclaringEvaluator() {
    let completion = expectation(description: "exclusive query evaluation")
    var genericCalls = 0
    let answers = StubSource(
      identifier: "plugin:answers",
      queryEvaluationSurfaces: [.flashlight],
      queryEvaluationPrefixes: ["="],
      queryEvaluationHandler: { request, done in
        XCTAssertEqual(request.exclusivePrefix, "=")
        done([Candidate(title: "2")])
      })
    let generic = StubSource(
      identifier: "plugin:generic",
      queryEvaluationSurfaces: [.flashlight],
      queryEvaluationHandler: { _, done in
        genericCalls += 1
        done([Candidate(title: "unrelated")])
      })
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: { [answers, generic] })

    registry.evaluateQuery(
      QueryEvaluationRequest(
        surface: .flashlight,
        text: "=1+1",
        exclusivePrefix: "=")
    ) { candidates in
      XCTAssertEqual(candidates.map(\.title), ["2"])
      completion.fulfill()
    }

    wait(for: [completion], timeout: 1)
    XCTAssertEqual(genericCalls, 0)
  }

  func testMainThreadQueryReplySettlesWithoutASecondRunloopHop() {
    let completion = expectation(description: "query evaluation")
    var evaluatorCallbackIsActive = false
    let evaluator = StubSource(
      identifier: "plugin:answers",
      queryEvaluationSurfaces: [.flashlight],
      queryEvaluationHandler: { _, done in
        evaluatorCallbackIsActive = true
        done([Candidate(title: "2")])
        evaluatorCallbackIsActive = false
      })
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: { [evaluator] })

    registry.evaluateQuery(
      QueryEvaluationRequest(surface: .flashlight, text: "1+1")
    ) { candidates in
      XCTAssertTrue(
        evaluatorCallbackIsActive,
        "a main-thread plugin reply must not be queued behind its aggregate deadline")
      XCTAssertEqual(candidates.map(\.title), ["2"])
      completion.fulfill()
    }

    wait(for: [completion], timeout: 1)
  }

  func testQueryEvaluatorTimeoutReturnsSettledAnswersOnce() {
    let completion = expectation(description: "query timeout")
    let fast = StubSource(
      identifier: "plugin:fast",
      queryEvaluationSurfaces: [.flashlight],
      queryEvaluationHandler: { _, done in done([Candidate(title: "fast")]) })
    let stalled = StubSource(
      identifier: "plugin:stalled",
      queryEvaluationSurfaces: [.flashlight],
      queryEvaluationHandler: { _, _ in })
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: { [fast, stalled] })

    registry.evaluateQuery(
      QueryEvaluationRequest(surface: .flashlight, text: "2+2"),
      timeoutMs: 5
    ) { candidates in
      XCTAssertEqual(candidates.map(\.title), ["fast"])
      completion.fulfill()
    }

    wait(for: [completion], timeout: 1)
  }

  func testQueryEvaluatorsRespectPluginActivationPolicy() {
    let completion = expectation(description: "active query evaluators")
    var inactiveCalls = 0
    let active = StubSource(
      identifier: "plugin:active",
      activationPolicy: .always,
      queryEvaluationSurfaces: [.flashlight],
      queryEvaluationHandler: { _, done in done([Candidate(title: "active")]) })
    let inactive = StubSource(
      identifier: "plugin:inactive",
      activationPolicy: .bundleIDs(["invalid.bundle"]),
      queryEvaluationSurfaces: [.flashlight],
      queryEvaluationHandler: { _, done in
        inactiveCalls += 1
        done([Candidate(title: "inactive")])
      })
    let registry = SourceRegistry(
      descriptors: [],
      isTerminalEmulator: { _ in false },
      runningApplications: [],
      pluginSourcesProvider: { [active, inactive] })

    registry.evaluateQuery(
      QueryEvaluationRequest(surface: .flashlight, text: "3+3")
    ) { candidates in
      XCTAssertEqual(candidates.map(\.title), ["active"])
      completion.fulfill()
    }

    wait(for: [completion], timeout: 1)
    XCTAssertEqual(inactiveCalls, 0)
  }

  /// The source chain asks only the sources that declare the command, in
  /// contextual-priority order: `.unhandled` moves on, `.failed` and
  /// `.performed` stop the chain and are attributed to the source.
  func testSourceChainConsultsOnlySourcesDeclaringTheCommand() throws {
    let app = try XCTUnwrap(
      NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
    let context = AppContext(
      bundleIdentifier: try XCTUnwrap(app.bundleIdentifier), processID: app.processIdentifier,
      runningApp: app, frontWindowFrame: .zero, allScreensFrame: .zero)
    let tabNext = CommandName("tab", "next")
    let tabClose = CommandName("tab", "close")
    var asked: [String] = []
    let declines = StubSource(
      identifier: "plugin:declines", priority: 50, supportsHandler: { _ in true },
      commands: [tabNext, tabClose],
      performHandler: { command in
        asked.append("declines:\(command)")
        return .unhandled
      })
    let performs = StubSource(
      identifier: "plugin:performs", priority: 10, supportsHandler: { _ in true },
      commands: [tabNext],
      performHandler: { command in
        asked.append("performs:\(command)")
        return .performed(pid: 7)
      })
    let fails = StubSource(
      identifier: "plugin:fails", priority: 5, supportsHandler: { _ in true },
      commands: [tabNext, tabClose],
      performHandler: { command in
        asked.append("fails:\(command)")
        return .failed(reason: "broke")
      })
    let elsewhere = StubSource(
      identifier: "plugin:elsewhere", priority: 99, supportsHandler: { _ in false },
      commands: [tabNext],
      performHandler: { _ in
        XCTFail("a source whose selector does not match is never asked")
        return .performed(pid: 1)
      })
    let registry = SourceRegistry(
      descriptors: [], isTerminalEmulator: { _ in false }, runningApplications: [],
      pluginSourcesProvider: { [fails, performs, declines, elsewhere] })

    XCTAssertEqual(
      registry.claimants(of: tabNext, in: context),
      ["plugin:declines", "plugin:performs", "plugin:fails"])
    XCTAssertEqual(
      registry.claimants(of: tabClose, in: context), ["plugin:declines", "plugin:fails"])
    XCTAssertEqual(registry.claimants(of: CommandName("tab", "new"), in: context), [])

    func perform(_ name: CommandName) -> SourceCommandResult {
      let done = expectation(description: name.description)
      var result = SourceCommandResult.unhandled
      registry.perform(SourceCommand(name: name, arguments: []), in: context) { outcome in
        result = outcome
        done.fulfill()
      }
      wait(for: [done], timeout: 1)
      return result
    }
    asked = []
    let next = perform(tabNext)
    XCTAssertEqual(next.disposition, .performed)
    XCTAssertEqual(next.targetPID, 7)
    XCTAssertEqual(next.source, "plugin:performs")
    XCTAssertEqual(
      asked, ["declines:tab next", "performs:tab next"], "the chain stops at a performer")

    asked = []
    let close = perform(tabClose)
    XCTAssertEqual(close.disposition, .failed)
    XCTAssertEqual(close.failureReason, "broke")
    XCTAssertEqual(close.source, "plugin:fails")
    XCTAssertEqual(asked, ["declines:tab close", "fails:tab close"], "a failure owns the command")

    asked = []
    XCTAssertEqual(perform(CommandName("tab", "new")).disposition, .unhandled)
    XCTAssertEqual(asked, [], "no source declares it, so none is asked")
  }
}

/// A provider that answers when the test says so, on the queue the test
/// picks, the way a plugin's reply arrives.
private final class DeferredStubSource: StubSource, DeferredHintProvider {
  private let lock = NSLock()
  private var pending: [([JumpTarget]) -> Void] = []
  private(set) var asked = 0

  func discover(in context: AppContext, completion: @escaping ([JumpTarget]) -> Void) {
    lock.lock()
    asked += 1
    pending.append(completion)
    lock.unlock()
  }

  /// Whether a pull is waiting for its answer.
  var isPending: Bool {
    lock.lock()
    defer { lock.unlock() }
    return !pending.isEmpty
  }

  func answer(_ targets: [JumpTarget]) {
    lock.lock()
    let completion = pending.removeFirst()
    lock.unlock()
    completion(targets)
  }
}

private class StubSource: FlashSource, FlashQueryEvaluator {
  let identifier: String
  let priority: Int
  let capabilities: FlashSourceCapabilities
  let activationPolicy: FlashSourceActivationPolicy
  let readinessPolicy: FlashSourceReadinessPolicy
  let fallsBackOnEmptyDiscovery: Bool
  private let candidatesHandler: (CandidateScope) -> [Candidate]
  private let snapshotHandler: (@escaping ([Candidate]) -> Void) -> Void
  private let matchHandler: (String) -> Candidate?
  private let supportsHandler: (AppContext) -> Bool
  private let documentURLHandler: (AppContext) -> String?
  private let discoverHandler: (AppContext) throws -> [JumpTarget]
  let navigationSchemes: Set<String>
  private let restoreHandler: (URL) -> SourceCommandResult
  let commands: Set<CommandName>
  private let performHandler: (SourceCommand) -> SourceCommandResult
  let candidateSourceLabels: [String]
  let candidateSourceDescriptors: [CandidateSourceDescriptor]
  let servesLiveCandidates: Bool
  let liveCandidatesDependOnText: Bool
  let queryEvaluationPriority: Int
  let queryEvaluationSurfaces: Set<QueryEvaluationSurface>
  let queryEvaluationPrefixes: Set<String>
  private let queryEvaluationHandler:
    (QueryEvaluationRequest, @escaping ([Candidate]) -> Void) -> Void
  var queryEvaluatorIdentifier: String { identifier }

  init(
    identifier: String,
    priority: Int = 0,
    capabilities: FlashSourceCapabilities = [],
    activationPolicy: FlashSourceActivationPolicy = .always,
    readinessPolicy: FlashSourceReadinessPolicy = .activationOnly,
    fallsBackOnEmptyDiscovery: Bool = false,
    candidateSourceLabels: [String] = [],
    candidateSourceDescriptors: [CandidateSourceDescriptor] = [],
    servesLiveCandidates: Bool = false,
    liveCandidatesDependOnText: Bool = true,
    queryEvaluationPriority: Int = 0,
    queryEvaluationSurfaces: Set<QueryEvaluationSurface> = [],
    queryEvaluationPrefixes: Set<String> = [],
    navigationSchemes: Set<String> = [],
    candidatesHandler: @escaping (CandidateScope) -> [Candidate] = { _ in [] },
    snapshotHandler: ((@escaping ([Candidate]) -> Void) -> Void)? = nil,
    matchHandler: @escaping (String) -> Candidate? = { _ in nil },
    supportsHandler: @escaping (AppContext) -> Bool = { _ in false },
    documentURLHandler: @escaping (AppContext) -> String? = { _ in nil },
    discoverHandler: @escaping (AppContext) throws -> [JumpTarget] = { _ in [] },
    queryEvaluationHandler:
      @escaping (QueryEvaluationRequest, @escaping ([Candidate]) -> Void) -> Void =
      { _, done in done([]) },
    restoreHandler: @escaping (URL) -> SourceCommandResult = { _ in .unhandled },
    commands: Set<CommandName> = [],
    performHandler: @escaping (SourceCommand) -> SourceCommandResult = { _ in .unhandled }
  ) {
    self.identifier = identifier
    self.priority = priority
    self.capabilities = capabilities
    self.activationPolicy = activationPolicy
    self.readinessPolicy = readinessPolicy
    self.fallsBackOnEmptyDiscovery = fallsBackOnEmptyDiscovery
    self.candidateSourceLabels = candidateSourceLabels
    self.candidateSourceDescriptors =
      candidateSourceDescriptors.isEmpty
      ? candidateSourceLabels.map {
        // A stub's type: its label's last word (`firefox.tabs` → tabs).
        CandidateSourceDescriptor(
          name: $0, type: String($0.split(separator: ".").last ?? Substring($0)))
      }
      : candidateSourceDescriptors
    self.servesLiveCandidates = servesLiveCandidates
    self.liveCandidatesDependOnText = liveCandidatesDependOnText
    self.navigationSchemes = navigationSchemes
    self.queryEvaluationPriority = queryEvaluationPriority
    self.queryEvaluationSurfaces = queryEvaluationSurfaces
    self.queryEvaluationPrefixes = queryEvaluationPrefixes
    self.queryEvaluationHandler = queryEvaluationHandler
    self.candidatesHandler = candidatesHandler
    self.snapshotHandler =
      snapshotHandler ?? { done in
        done(candidatesHandler(.all))
      }
    self.matchHandler = matchHandler
    self.supportsHandler = supportsHandler
    self.documentURLHandler = documentURLHandler
    self.discoverHandler = discoverHandler
    self.restoreHandler = restoreHandler
    self.commands = commands
    self.performHandler = performHandler
  }

  func supports(_ context: AppContext) -> Bool { supportsHandler(context) }

  func perform(
    _ command: SourceCommand,
    in context: AppContext,
    environment: FlashSourceEnvironment,
    completion: @escaping (SourceCommandResult) -> Void
  ) {
    completion(performHandler(command))
  }

  func discover(in context: AppContext) throws -> [JumpTarget] {
    try discoverHandler(context)
  }

  func candidates(
    in environment: FlashSourceEnvironment,
    scope: CandidateScope
  ) -> [Candidate] {
    candidatesHandler(scope)
  }

  func snapshotCandidates(
    in environment: FlashSourceEnvironment,
    scope: CandidateScope,
    completion: @escaping ([Candidate]) -> Void
  ) {
    _ = scope
    snapshotHandler(completion)
  }

  func evaluateQuery(
    _ request: QueryEvaluationRequest,
    in environment: FlashSourceEnvironment,
    completion: @escaping ([Candidate]) -> Void
  ) {
    queryEvaluationHandler(request, completion)
  }

  func candidate(
    matching target: String,
    in environment: FlashSourceEnvironment
  ) -> Candidate? {
    matchHandler(target)
  }

  func documentURL(in context: AppContext) -> String? {
    documentURLHandler(context)
  }

  func restoreNavigation(
    to url: URL,
    environment: FlashSourceEnvironment,
    completion: @escaping (SourceCommandResult) -> Void
  ) {
    completion(restoreHandler(url))
  }
}

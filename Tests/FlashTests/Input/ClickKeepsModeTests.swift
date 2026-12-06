import AppKit
import FlashCore
import XCTest

@testable import flash

/// Smart INSERT mode entry and NORMAL preservation contract for clicks, hints,
/// mouse grid, pointer/repeat commits, and typing-intent commands:
/// - Unmodified primary `F` (`mouse grid`) and physical primary left-clicks on
///   external app windows always enter INSERT directly (including when clicking
///   through active hints, while rejecting Flash chrome, revealed menu bar /
///   layer-25 `NSStatusItem`s, Dock / Mission Control / Notification Center /
///   Control Center layers 17–21, bare desktop wallpaper, and non-`.normal`
///   modes like `.layer`/`.hold`/`.visual`).
/// - Plain primary `f` (`mouse target`) and `s` (`mouse text`) enter INSERT
///   ONLY when target metadata marks a text input (`target.isTextInput`) or a
///   terminal input pane (`tmux-pane`, `wezterm-pane`, `kitty-pane`). Non-input
///   buttons, rows, static text, links, terminal links, tmux status tabs/titles,
///   terminal chrome, modified/secondary/middle clicks, chains, and system
///   surfaces stay in NORMAL without any post-click focus-change probe.
/// - `mouse pointer` and `mouse repeat` remain smart-probed.
final class ClickKeepsModeTests: XCTestCase {
  private typealias Policy = NormalModePointerPolicy

  override func setUp() {
    super.setUp()
    TerminalEmulatorFixture.declareOfficial()
  }

  // MARK: The mouse

  /// Every primary or middle click in NORMAL goes to the app; a right click
  /// suspends for its menu.
  func testEveryAppClickPolicyRoutesCleanly() {
    for hasHints in [false, true] {
      for action in [JumpAction.leftClick, .doubleClick, .tripleClick, .middleClick] {
        XCTAssertEqual(
          Policy.appClickDecision(
            mode: .normal, wasCommandLine: false, hasHints: hasHints, action: action),
          .keepNormal, "\(action)")
        XCTAssertEqual(
          Policy.pointerDecision(
            mode: .normal, overlayInputMode: .normal, hasHints: hasHints,
            activationInFlight: false,
            intent: .click(
              OverlayPointerClick(action: action, location: CGPoint(x: 400, y: 400), modifiers: [])
            ),
            pointIsInMenuBar: false),
          .app(.keepNormal), "\(action)")
      }
      XCTAssertEqual(
        Policy.appClickDecision(
          mode: .normal, wasCommandLine: false, hasHints: hasHints, action: .rightClick),
        .suspendForNativeSurface(dismissHints: hasHints))
    }
  }

  /// A delegate in NORMAL whose mode effects do nothing (they need a running
  /// app) and whose capture runs through the tap, so a recapture orders no
  /// window in.
  private func delegate() -> AppDelegate {
    _ = NSApplication.shared
    let delegate = AppDelegate()
    delegate.monitor = AppMonitor(
      registry: SourceRegistry(descriptors: [], runningApplications: []), config: .default)
    delegate.overlay = OverlayPanel()
    delegate.overlay.keyboardCaptureActive = true
    delegate.modeStore.dispatch(.startup(advancedEnabled: true))
    delegate.modeStore.perform = { _, _, _ in }
    return delegate
  }

  private func drainMain() {
    let drained = expectation(description: "main queue drained")
    DispatchQueue.main.async { DispatchQueue.main.async { drained.fulfill() } }
    wait(for: [drained], timeout: 5)
  }

  private func gesture(
    origin: SmartInsertPolicy.ClickOrigin,
    _ action: JumpAction = .leftClick,
    modifiers: ClickModifiers = [],
    bundleID: String? = "com.example.app",
    isExternalAppSurface: Bool = true
  ) -> AppDelegate.PointerGesture {
    AppDelegate.PointerGesture(
      kind: .click(action), point: CGPoint(x: 400, y: 400), modifiers: modifiers, origin: origin,
      pid: 42, targetBundleID: bundleID, isExternalAppSurface: isExternalAppSurface)
  }

  private func gesture(
    on target: JumpTarget?,
    _ action: JumpAction = .leftClick,
    modifiers: ClickModifiers = [],
    bundleID: String? = "com.example.app",
    isBigram: Bool = false,
    isExternalAppSurface: Bool = true
  ) -> AppDelegate.PointerGesture {
    let origin: SmartInsertPolicy.ClickOrigin
    if let target {
      origin = isBigram ? .bigram(target) : .hint(target)
    } else {
      origin = .grid
    }
    return gesture(
      origin: origin, action, modifiers: modifiers, bundleID: bundleID,
      isExternalAppSurface: isExternalAppSurface)
  }

  /// Typing targets: a text field, a secure password field, a text area, and a
  /// tmux pane.
  private let inputs = [
    JumpTarget(
      id: "field", frame: CGRect(x: 380, y: 390, width: 200, height: 22), role: "AXTextField",
      pid: 42, isTextInput: true, providerID: "ax"),
    JumpTarget(
      id: "password", frame: CGRect(x: 380, y: 390, width: 200, height: 22),
      role: "AXSecureTextField", pid: 42, isTextInput: true, providerID: "ax"),
    JumpTarget(
      id: "area", frame: CGRect(x: 0, y: 0, width: 800, height: 600), role: "AXTextArea",
      pid: 42, isTextInput: true, providerID: "ax"),
    JumpTarget(
      id: "pane", frame: CGRect(x: 390, y: 390, width: 20, height: 20), role: "tmux-pane",
      pid: 42, providerID: "plugin:tmux"),
  ]

  /// Primary unmodified `f` and `s` commits enter INSERT immediately ONLY on
  /// text inputs and terminal input panes (`tmux-pane`, `wezterm-pane`,
  /// `kitty-pane`). Non-input targets (even inside a declared terminal emulator)
  /// stay in NORMAL without probing; `F` (`mouse grid`) always enters INSERT on
  /// external app windows.
  func testPrimaryHintCommitOnInputEntersInsertAndNonInputsStayNormal() {
    for target in inputs {
      let delegate = delegate()
      delegate.finishPointerGesture(
        gesture(on: target, .leftClick), followUp: .finish, wasNormalMode: true)
      XCTAssertEqual(delegate.modeStore.mode, .insert, "\(target.id) must enter INSERT")
    }
    for nonInputInTerminal in [
      JumpTarget(
        id: "term-group", frame: CGRect(x: 10, y: 10, width: 100, height: 30), role: "AXGroup",
        pid: 42, isTextInput: false, providerID: "ax"),
      JumpTarget(
        id: "tmux-tab", frame: CGRect(x: 10, y: 10, width: 80, height: 16), role: "tmux-window",
        pid: 42, isTextInput: false, providerID: "plugin:tmux"),
      JumpTarget(
        id: "tmux-title", frame: CGRect(x: 10, y: 30, width: 80, height: 16),
        role: "tmux-pane-title", pid: 42, isTextInput: false, providerID: "plugin:tmux"),
      JumpTarget(
        id: "status-word", frame: CGRect(x: 10, y: 10, width: 40, height: 16),
        role: "AXStaticText", pid: 42, isTextInput: false, providerID: "words"),
    ] {
      let termDelegate = delegate()
      termDelegate.finishPointerGesture(
        gesture(
          on: nonInputInTerminal, .leftClick, bundleID: "org.alacritty",
          isBigram: nonInputInTerminal.providerID == "words"),
        followUp: .finish, wasNormalMode: true)
      XCTAssertEqual(
        termDelegate.modeStore.mode, .normal,
        "non-input \(nonInputInTerminal.id) in terminal must stay NORMAL")
    }

    // Grid commit (`F`) on a declared terminal enters INSERT immediately.
    let gridTermDelegate = delegate()
    gridTermDelegate.finishPointerGesture(
      gesture(on: nil, .leftClick, bundleID: "com.mitchellh.ghostty"),
      followUp: .finish, wasNormalMode: true)
    XCTAssertEqual(gridTermDelegate.modeStore.mode, .insert, "grid on terminal enters INSERT")
  }

  /// Links, terminal links, modified clicks, secondary/middle clicks, and
  /// non-input buttons preserve NORMAL.
  func testLinksTerminalLinksModifiedAndNonPrimaryClicksStayNormal() {
    let link = JumpTarget(
      id: "link", frame: CGRect(x: 10, y: 10, width: 80, height: 20), role: "AXLink",
      pid: 42, providerID: "ax")
    let terminalLink = JumpTarget(
      id: "tlink", frame: CGRect(x: 10, y: 10, width: 80, height: 20),
      role: JumpTarget.terminalLinkRole, pid: 42, providerID: "plugin:tmux")
    let ocrLink = JumpTarget(
      id: "ocrlink", frame: CGRect(x: 10, y: 10, width: 120, height: 20),
      role: JumpTarget.ocrLinkRole, url: "https://example.com/docs",
      pid: 42, providerID: "ocr")
    let button = JumpTarget(
      id: "btn", frame: CGRect(x: 10, y: 10, width: 80, height: 20), role: "AXButton",
      pid: 42, providerID: "ax")

    // AXLink, FlashTerminalLink, and FlashOCRLink stay NORMAL even inside a terminal emulator.
    for (target, bundle) in [
      (link, "com.apple.Safari"),
      (terminalLink, "com.mitchellh.ghostty"),
      (ocrLink, "org.alacritty"),
    ] {
      let delegate = delegate()
      delegate.finishPointerGesture(
        gesture(on: target, .leftClick, bundleID: bundle), followUp: .finish, wasNormalMode: true)
      XCTAssertEqual(delegate.modeStore.mode, .normal, "\(target.id) must stay NORMAL")
    }

    // Direct URL open policy for FlashOCRLink and AX-extracted FlashTerminalLink.
    let plainClick: MouseCommand = .click(.leftClick, modifiers: [])
    XCTAssertEqual(
      AppDelegate.directOpenURL(for: ocrLink, command: plainClick, heldModifiers: [])?
        .absoluteString,
      "https://example.com/docs")
    let axTerminalLink = JumpTarget(
      id: "ax-tlink", frame: CGRect(x: 10, y: 10, width: 120, height: 20),
      role: JumpTarget.terminalLinkRole, url: "http://localhost:3000/api",
      pid: 42, providerID: AppMonitor.accessibilityProviderID)
    XCTAssertEqual(
      AppDelegate.directOpenURL(for: axTerminalLink, command: plainClick, heldModifiers: [])?
        .absoluteString,
      "http://localhost:3000/api")
    // tmux plugin terminal links keep Shift-click delivery so Alacritty/tmux link handlers run.
    let tmuxTerminalLink = JumpTarget(
      id: "tmux-tlink", frame: CGRect(x: 10, y: 10, width: 120, height: 20),
      role: JumpTarget.terminalLinkRole, url: "https://example.com",
      pid: 42, providerID: "plugin:tmux")
    XCTAssertNil(
      AppDelegate.directOpenURL(for: tmuxTerminalLink, command: plainClick, heldModifiers: []))
    // Modified clicks, secondary clicks, non-web schemes, and paths fall through to host clicks.
    XCTAssertNil(
      AppDelegate.directOpenURL(for: ocrLink, command: plainClick, heldModifiers: .command))
    XCTAssertNil(
      AppDelegate.directOpenURL(
        for: ocrLink, command: .click(.rightClick, modifiers: []), heldModifiers: []))
    let ocrPath = JumpTarget(
      id: "ocrpath", frame: CGRect(x: 10, y: 10, width: 120, height: 20),
      role: JumpTarget.ocrLinkRole, url: "./bin/deploy", pid: 42, providerID: "ocr")
    XCTAssertNil(AppDelegate.directOpenURL(for: ocrPath, command: plainClick, heldModifiers: []))

    // Modified clicks and secondary/middle clicks on an input stay NORMAL.
    for target in inputs {
      let cmdDelegate = delegate()
      cmdDelegate.finishPointerGesture(
        gesture(on: target, .leftClick, modifiers: .command), followUp: .finish, wasNormalMode: true
      )
      XCTAssertEqual(cmdDelegate.modeStore.mode, .normal, "cmd-click on \(target.id)")

      for nonPrimary in [JumpAction.middleClick, .rightClick] {
        let delegate = delegate()
        delegate.finishPointerGesture(
          gesture(on: target, nonPrimary), followUp: .finish, wasNormalMode: true)
        XCTAssertEqual(delegate.modeStore.mode, .normal, "\(nonPrimary) on \(target.id)")
      }
    }

    // Plain button starts in NORMAL (its post-click probe only enters INSERT if
    // a newly-focused editable element appears).
    let btnDelegate = delegate()
    btnDelegate.finishPointerGesture(
      gesture(on: button, .leftClick), followUp: .finish, wasNormalMode: true)
    XCTAssertEqual(btnDelegate.modeStore.mode, .normal)
  }

  /// A chain's click (`--multi`) keeps NORMAL so the user can keep
  /// picking targets until Escape ends the chain.
  func testAChainKeepsNormalAfterAClickOnAnInputAndAfterItEnds() {
    for target in inputs {
      let delegate = delegate()
      delegate.finishPointerGesture(
        gesture(on: target), followUp: .rearmHints, wasNormalMode: true)
      drainMain()
      XCTAssertEqual(delegate.modeStore.mode, .normal, "\(target.id)")
      delegate.cancelOverlay()
      XCTAssertEqual(delegate.modeStore.mode, .normal, "the chain ended")
    }
  }

  /// Bug 7 regression: `suspendNormalCaptureForNativeSurface` only suspends
  /// when in `.normal`; calling it in `.insert` or `.disabled` must not arm a
  /// stale native-surface suspension.
  func testSuspendNormalCaptureForNativeSurfaceRequiresNormalMode() {
    let delegate = delegate()
    delegate.modeStore.dispatch(.enterInsert(.explicitCommand))
    XCTAssertEqual(delegate.modeStore.mode, .insert)
    delegate.suspendNormalCaptureForNativeSurface(reason: "test_in_insert")
    XCTAssertFalse(delegate.nativeSurfaceSuspended)

    delegate.modeStore.dispatch(.enterNormal)
    delegate.suspendNormalCaptureForNativeSurface(reason: "test_in_normal")
    XCTAssertTrue(delegate.nativeSurfaceSuspended)
  }

  // MARK: Direct INSERT on `F` (`mouse grid`) & physical primary left-click

  func testMouseGridUnmodifiedPrimaryClickEntersInsertOnExternalAppAndGuardsChrome() {
    // External app window (non-terminal) enters INSERT immediately on `F`.
    let appDelegate = delegate()
    appDelegate.finishPointerGesture(
      gesture(origin: .grid, .leftClick, bundleID: "com.apple.Safari", isExternalAppSurface: true),
      followUp: .finish, wasNormalMode: true)
    XCTAssertEqual(appDelegate.modeStore.mode, .insert)

    // Bare desktop wallpaper (`targetBundleID == nil`) stays in NORMAL.
    let desktopDelegate = delegate()
    desktopDelegate.finishPointerGesture(
      gesture(origin: .grid, .leftClick, bundleID: nil, isExternalAppSurface: false),
      followUp: .finish, wasNormalMode: true)
    XCTAssertEqual(desktopDelegate.modeStore.mode, .normal)

    // Flash's own chrome (`isExternalAppSurface == false`) stays in NORMAL.
    let flashChromeDelegate = delegate()
    flashChromeDelegate.finishPointerGesture(
      gesture(
        origin: .grid, .leftClick, bundleID: "com.apple.Safari", isExternalAppSurface: false),
      followUp: .finish, wasNormalMode: true)
    XCTAssertEqual(flashChromeDelegate.modeStore.mode, .normal)

    // Secondary, middle, modified, multi (`rearmGrid`), and drag/select (`recapture`) stay NORMAL.
    for (action, mods, followUp):
      (
        JumpAction, ClickModifiers, AppDelegate.PointerCommitFollowUp
      ) in [
        (.rightClick, [], .finish),
        (.middleClick, [], .finish),
        (.leftClick, .command, .finish),
        (.leftClick, .shift, .finish),
        (.leftClick, [], .rearmGrid(nil)),
        (.leftClick, [], .recapture),
      ]
    {
      let d = delegate()
      d.finishPointerGesture(
        gesture(origin: .grid, action, modifiers: mods, bundleID: "com.apple.Safari"),
        followUp: followUp, wasNormalMode: true)
      XCTAssertEqual(d.modeStore.mode, .normal, "\(action) \(mods) \(followUp)")
    }

    // Inside `.layer` or `.hold`, a grid commit does NOT enter INSERT.
    let layerDelegate = delegate()
    layerDelegate.modeStore.dispatch(.enterLayer(name: "window", sticky: true))
    layerDelegate.finishPointerGesture(
      gesture(origin: .grid, .leftClick, bundleID: "com.apple.Safari"),
      followUp: .finish, wasNormalMode: true)
    XCTAssertTrue(layerDelegate.modeStore.mode.isLayer, "must stay in layer, not enter INSERT")

    let holdDelegate = delegate()
    holdDelegate.modeStore.dispatch(.buttonHeld(.hold))
    holdDelegate.finishPointerGesture(
      gesture(origin: .grid, .leftClick, bundleID: "com.apple.Safari"),
      followUp: .finish, wasNormalMode: true)
    XCTAssertTrue(holdDelegate.modeStore.mode.isHold, "must stay in hold, not enter INSERT")
  }

  func testPhysicalPrimaryLeftClickDirectInsertAndSurfaceSafetyGuards() {
    let clickPoint = CGPoint(x: 400, y: 400)
    let frontmostClick = OverlayPointerClick(
      action: .leftClick, location: clickPoint, modifiers: [], flashWasActive: false,
      frontmostPIDAtClick: 42)

    // 1. Plain external app window (layer 0) enters INSERT immediately on `leftMouseDown`.
    let externalDelegate = delegate()
    externalDelegate.topmostSurfaceProvider = { _ in
      TopmostSurface(pid: 42, layer: 0, bundleIdentifier: "com.apple.Safari")
    }
    externalDelegate.overlayDidCancelByPointer(.click(frontmostClick))
    XCTAssertEqual(externalDelegate.modeStore.mode, .insert)

    // 1b. Physically clicking an external app window while hints are displayed
    // dismisses hints AND enters INSERT immediately.
    let activeHintsDelegate = delegate()
    activeHintsDelegate.hintSession.hints = [
      AssignedHint(
        target: JumpTarget(
          id: "h1", frame: CGRect(x: 100, y: 100, width: 80, height: 24), role: "AXButton",
          pid: 42, providerID: "ax"),
        label: "a")
    ]
    activeHintsDelegate.topmostSurfaceProvider = { _ in
      TopmostSurface(pid: 42, layer: 0, bundleIdentifier: "com.apple.Safari")
    }
    activeHintsDelegate.overlayDidCancelByPointer(.click(frontmostClick))
    XCTAssertTrue(activeHintsDelegate.hintSession.hints.isEmpty)
    XCTAssertEqual(activeHintsDelegate.modeStore.mode, .insert)

    // 2. Layer-25 NSStatusItem (even owned by a non-system app) stays in NORMAL.
    let statusItemDelegate = delegate()
    statusItemDelegate.topmostSurfaceProvider = { _ in
      TopmostSurface(
        pid: 42, layer: 25, bundleIdentifier: "com.flash.native-fixture")
    }
    statusItemDelegate.overlayDidCancelByPointer(.click(frontmostClick))
    XCTAssertEqual(statusItemDelegate.modeStore.mode, .normal)

    // 3. Layer-24 revealed native menu bar or `statusBarYieldsToNativeMenuBar` stays in NORMAL.
    let menuLayerDelegate = delegate()
    menuLayerDelegate.topmostSurfaceProvider = { _ in
      TopmostSurface(pid: 42, layer: 24, bundleIdentifier: "com.apple.Safari")
    }
    menuLayerDelegate.overlayDidCancelByPointer(.click(frontmostClick))
    XCTAssertEqual(menuLayerDelegate.modeStore.mode, .normal)

    let yieldedDelegate = delegate()
    yieldedDelegate.overlay.statusBarYieldsToNativeMenuBar = true
    yieldedDelegate.topmostSurfaceProvider = { _ in
      TopmostSurface(pid: 42, layer: 0, bundleIdentifier: "com.apple.Safari")
    }
    yieldedDelegate.overlayDidCancelByPointer(.click(frontmostClick))
    XCTAssertEqual(yieldedDelegate.modeStore.mode, .normal)

    // 4. Dock / Mission Control / Notification Center / Control Center (layers 17–21) stay NORMAL.
    for layer in 17...21 {
      let chromeDelegate = delegate()
      chromeDelegate.topmostSurfaceProvider = { _ in
        TopmostSurface(pid: 42, layer: layer, bundleIdentifier: "com.apple.Safari")
      }
      chromeDelegate.overlayDidCancelByPointer(.click(frontmostClick))
      XCTAssertEqual(chromeDelegate.modeStore.mode, .normal, "layer \(layer) must stay NORMAL")
    }
    for bundleID in SmartInsertPolicy.systemChromeBundleIdentifiers {
      let chromeBundleDelegate = delegate()
      chromeBundleDelegate.topmostSurfaceProvider = { _ in
        TopmostSurface(pid: 42, layer: 0, bundleIdentifier: bundleID)
      }
      chromeBundleDelegate.overlayDidCancelByPointer(.click(frontmostClick))
      XCTAssertEqual(chromeBundleDelegate.modeStore.mode, .normal, "\(bundleID) must stay NORMAL")
    }

    // 5. Bare desktop wallpaper (`topmost == nil`) stays in NORMAL.
    let wallpaperDelegate = delegate()
    wallpaperDelegate.topmostSurfaceProvider = { _ in nil }
    wallpaperDelegate.overlayDidCancelByPointer(.click(frontmostClick))
    XCTAssertEqual(wallpaperDelegate.modeStore.mode, .normal)

    // 6. Clicking Flash's own interactive status bar click window stays in NORMAL.
    let flashWindowDelegate = delegate()
    let barClickPanel = StatusBarClickPanel()
    barClickPanel.setFrame(CGRect(x: 350, y: 380, width: 200, height: 40), display: false)
    barClickPanel.orderFrontRegardless()
    defer { barClickPanel.orderOut(nil) }
    flashWindowDelegate.overlay.statusBarClickWindows = [barClickPanel]
    flashWindowDelegate.topmostSurfaceProvider = { _ in
      TopmostSurface(pid: 42, layer: 0, bundleIdentifier: "com.apple.Safari")
    }
    flashWindowDelegate.overlayDidCancelByPointer(.click(frontmostClick))
    XCTAssertEqual(flashWindowDelegate.modeStore.mode, .normal)

    // 7. Modified / middle / right physical clicks stay in NORMAL.
    for (action, mods): (JumpAction, ClickModifiers) in [
      (.leftClick, .command), (.leftClick, .shift), (.middleClick, []), (.rightClick, []),
    ] {
      let modDelegate = delegate()
      modDelegate.topmostSurfaceProvider = { _ in
        TopmostSurface(pid: 42, layer: 0, bundleIdentifier: "com.apple.Safari")
      }
      modDelegate.overlayDidCancelByPointer(
        .click(
          OverlayPointerClick(
            action: action, location: clickPoint, modifiers: mods, flashWasActive: false,
            frontmostPIDAtClick: 42)))
      XCTAssertEqual(modDelegate.modeStore.mode, .normal, "\(action) \(mods) must stay NORMAL")
    }

    // 8. Mode-gate fix: clicks inside `.layer`, `.hold`, and `.visual` never enter INSERT.
    let layerDelegate = delegate()
    layerDelegate.modeStore.dispatch(.enterLayer(name: "window", sticky: true))
    layerDelegate.topmostSurfaceProvider = { _ in
      TopmostSurface(pid: 42, layer: 0, bundleIdentifier: "com.apple.Safari")
    }
    layerDelegate.overlayDidCancelByPointer(.click(frontmostClick))
    XCTAssertTrue(layerDelegate.modeStore.mode.isLayer)

    let holdDelegate = delegate()
    holdDelegate.modeStore.dispatch(.buttonHeld(.hold))
    holdDelegate.topmostSurfaceProvider = { _ in
      TopmostSurface(pid: 42, layer: 0, bundleIdentifier: "com.apple.Safari")
    }
    holdDelegate.overlayDidCancelByPointer(.click(frontmostClick))
    XCTAssertTrue(holdDelegate.modeStore.mode.isHold)

    let visualDelegate = delegate()
    visualDelegate.modeStore.dispatch(.enterVisual(.charwise))
    visualDelegate.topmostSurfaceProvider = { _ in
      TopmostSurface(pid: 42, layer: 0, bundleIdentifier: "com.apple.Safari")
    }
    visualDelegate.overlayDidCancelByPointer(.click(frontmostClick))
    XCTAssertEqual(
      visualDelegate.modeStore.mode, .normal,
      "clicking during VISUAL leaves VISUAL to NORMAL without entering INSERT")
  }

  func testForwardedPhysicalClickEntersInsertAfterActivationAndHonorsCancellation() {
    let clickPoint = CGPoint(x: 400, y: 400)
    // Click on background app (PID 222 != frontmostPIDAtClick 111) requires forwarding.
    let backgroundClick = OverlayPointerClick(
      action: .leftClick, location: clickPoint, modifiers: [], flashWasActive: false,
      frontmostPIDAtClick: 111)

    let forwardDelegate = delegate()
    forwardDelegate.topmostSurfaceProvider = { _ in
      TopmostSurface(pid: 222, layer: 0, bundleIdentifier: "com.apple.Notes")
    }
    var capturedPosted: (() -> Void)?
    forwardDelegate.forwardPhysicalPointerClickOverride = { _, pid, posted in
      XCTAssertEqual(pid, 222)
      capturedPosted = posted
    }

    forwardDelegate.overlayDidCancelByPointer(.click(backgroundClick))
    XCTAssertNotNil(capturedPosted, "background click must be forwarded")
    XCTAssertEqual(
      forwardDelegate.modeStore.mode, .normal,
      "must stay NORMAL until forwarded activation+click completes")

    // Activating the target app itself during forwarding must NOT cancel the pending INSERT.
    forwardDelegate.cancelPostClickInsertProbeIfAppChanged(to: 222)
    capturedPosted?()
    XCTAssertEqual(
      forwardDelegate.modeStore.mode, .insert,
      "forwarded click completion must enter INSERT")

    // If a key or another app interrupts before the forwarded click completes, stay NORMAL.
    let cancelledDelegate = delegate()
    cancelledDelegate.topmostSurfaceProvider = { _ in
      TopmostSurface(pid: 222, layer: 0, bundleIdentifier: "com.apple.Notes")
    }
    var cancelledPosted: (() -> Void)?
    cancelledDelegate.forwardPhysicalPointerClickOverride = { _, _, posted in
      cancelledPosted = posted
    }
    cancelledDelegate.overlayDidCancelByPointer(.click(backgroundClick))
    cancelledDelegate.cancelPostClickInsertProbeIfAppChanged(to: 999)
    cancelledPosted?()
    XCTAssertEqual(
      cancelledDelegate.modeStore.mode, .normal,
      "switching to another app before forwarded click completes must cancel INSERT")
  }

  // MARK: Pure SmartInsertPolicy contract

  func testSmartInsertPolicyHintCommitDecisions() {
    let field = inputs[0]
    let button = JumpTarget(
      id: "btn", frame: CGRect(x: 0, y: 0, width: 40, height: 20), role: "AXButton",
      providerID: "ax")
    let link = JumpTarget(
      id: "link", frame: CGRect(x: 0, y: 0, width: 40, height: 20), role: "AXLink",
      providerID: "ax")
    let termLink = JumpTarget(
      id: "tlink", frame: CGRect(x: 0, y: 0, width: 40, height: 20),
      role: JumpTarget.terminalLinkRole, providerID: "plugin:tmux")

    // Verify `nonAppSurfaceProviders` matches every actual emitted system/Flash provider ID.
    XCTAssertEqual(
      SmartInsertPolicy.nonAppSurfaceProviders,
      [
        AppDelegate.dockProviderID,
        AppDelegate.menuBarProviderID,
        AppDelegate.notificationsProviderID,
        AppDelegate.screensProviderID,
        AppDelegate.statusBarProviderID,
      ])
    for provider in SmartInsertPolicy.nonAppSurfaceProviders {
      let item = JumpTarget(
        id: "sys-\(provider)", frame: CGRect(x: 0, y: 0, width: 40, height: 40),
        role: "AXButton", providerID: provider)
      XCTAssertEqual(
        SmartInsertPolicy.hintCommitAction(
          origin: .hint(item), targetBundleID: "com.apple.Safari", action: .leftClick, modifiers: []
        ),
        .stayNormal, "non-app provider \(provider) must stay NORMAL")
    }

    // `f` (`.hint`) and `s` (`.bigram`) enter INSERT ONLY on text inputs and
    // terminal input panes; non-input controls stay NORMAL with NO focus probe.
    XCTAssertEqual(
      SmartInsertPolicy.hintCommitAction(
        origin: .hint(field), targetBundleID: "com.apple.Safari", action: .leftClick, modifiers: []),
      .enterImmediately(.hintInputCommit))
    XCTAssertEqual(
      SmartInsertPolicy.hintCommitAction(
        origin: .bigram(field), targetBundleID: "com.apple.Safari", action: .leftClick,
        modifiers: []),
      .enterImmediately(.mouseGridInputCommit))
    for paneRole in ["tmux-pane", "wezterm-pane", "kitty-pane"] {
      let pane = JumpTarget(
        id: paneRole, frame: CGRect(x: 0, y: 0, width: 24, height: 16), role: paneRole,
        pid: 42, providerID: "plugin:tmux")
      XCTAssertEqual(
        SmartInsertPolicy.hintCommitAction(
          origin: .hint(pane), targetBundleID: "org.alacritty", action: .leftClick, modifiers: []),
        .enterImmediately(.hintInputCommit), paneRole)
    }
    let row = JumpTarget(
      id: "row", frame: CGRect(x: 0, y: 0, width: 200, height: 32), role: "AXRow",
      providerID: "ax")
    let staticText = JumpTarget(
      id: "text", frame: CGRect(x: 0, y: 0, width: 80, height: 16), role: "AXStaticText",
      isTextInput: false, providerID: "words")
    let tmuxWindow = JumpTarget(
      id: "tab", frame: CGRect(x: 0, y: 0, width: 60, height: 16), role: "tmux-window",
      isTextInput: false, providerID: "plugin:tmux")
    let tmuxTitle = JumpTarget(
      id: "title", frame: CGRect(x: 0, y: 0, width: 60, height: 16), role: "tmux-pane-title",
      isTextInput: false, providerID: "plugin:tmux")
    let termGroup = JumpTarget(
      id: "group", frame: CGRect(x: 0, y: 0, width: 60, height: 24), role: "AXGroup",
      isTextInput: false, providerID: "ax")
    for (origin, bundle) in [
      (SmartInsertPolicy.ClickOrigin.hint(button), "com.tinyspeck.slackmacgap"),
      (.hint(row), "com.tinyspeck.slackmacgap"),
      (.bigram(button), "com.apple.Safari"),
      (.bigram(staticText), "com.tinyspeck.slackmacgap"),
      (.bigram(staticText), "org.alacritty"),
      (.hint(tmuxWindow), "org.alacritty"),
      (.hint(tmuxTitle), "org.alacritty"),
      (.hint(termGroup), "com.mitchellh.ghostty"),
    ] {
      XCTAssertEqual(
        SmartInsertPolicy.hintCommitAction(
          origin: origin, targetBundleID: bundle, action: .leftClick, modifiers: []),
        .stayNormal, "non-input \(origin) in \(bundle) must stay NORMAL without probing")
    }
    XCTAssertEqual(
      SmartInsertPolicy.hintCommitAction(
        origin: .hint(link), targetBundleID: "com.apple.Safari", action: .leftClick, modifiers: []),
      .stayNormal)
    XCTAssertEqual(
      SmartInsertPolicy.hintCommitAction(
        origin: .hint(termLink), targetBundleID: "com.mitchellh.ghostty", action: .leftClick,
        modifiers: []),
      .stayNormal)
    XCTAssertEqual(
      SmartInsertPolicy.hintCommitAction(
        origin: .hint(field), targetBundleID: "com.apple.Safari", action: .leftClick, modifiers: [],
        isChain: true),
      .stayNormal)

    // `F` (`.grid`) enters INSERT immediately on any external app window, and stays NORMAL
    // on system chrome, Flash's own UI, bare desktop (`nil`), or non-external surfaces.
    XCTAssertEqual(
      SmartInsertPolicy.hintCommitAction(
        origin: .grid, targetBundleID: "com.apple.Safari", action: .leftClick, modifiers: []),
      .enterImmediately(.mouseGridInputCommit))
    XCTAssertEqual(
      SmartInsertPolicy.hintCommitAction(
        origin: .grid, targetBundleID: "com.mitchellh.ghostty", action: .leftClick, modifiers: []),
      .enterImmediately(.mouseGridInputCommit))
    XCTAssertEqual(
      SmartInsertPolicy.hintCommitAction(
        origin: .grid, targetBundleID: nil, action: .leftClick, modifiers: []),
      .stayNormal)
    XCTAssertEqual(
      SmartInsertPolicy.hintCommitAction(
        origin: .grid, targetBundleID: "com.apple.dock", action: .leftClick, modifiers: []),
      .stayNormal)
    XCTAssertEqual(
      SmartInsertPolicy.hintCommitAction(
        origin: .grid, targetBundleID: "com.apple.Safari", action: .leftClick, modifiers: [],
        isExternalAppSurface: false),
      .stayNormal)
    XCTAssertEqual(
      SmartInsertPolicy.hintCommitAction(
        origin: .grid, targetBundleID: "com.flash.app", action: .leftClick, modifiers: [],
        flashBundleIdentifier: "com.flash.app"),
      .stayNormal)

    // `mouse pointer` (`.pointer`) and `mouse repeat` (`.repeatClick`) stay smart-probed.
    for origin in [SmartInsertPolicy.ClickOrigin.pointer, .repeatClick] {
      XCTAssertEqual(
        SmartInsertPolicy.hintCommitAction(
          origin: origin, targetBundleID: "com.mitchellh.ghostty", action: .leftClick,
          modifiers: []),
        .enterImmediately(.mouseGridInputCommit))
      XCTAssertEqual(
        SmartInsertPolicy.hintCommitAction(
          origin: origin, targetBundleID: "com.apple.Safari", action: .leftClick, modifiers: []),
        .probeFocusChange(.mouseGridInputCommit, hitTestPoint: true))
      XCTAssertEqual(
        SmartInsertPolicy.hintCommitAction(
          origin: origin, targetBundleID: "com.apple.dock", action: .leftClick, modifiers: []),
        .stayNormal)
      XCTAssertEqual(
        SmartInsertPolicy.hintCommitAction(
          origin: origin, targetBundleID: nil, action: .leftClick, modifiers: []),
        .stayNormal)
    }
  }

  func testSmartInsertPolicyPhysicalClickEligibilityAndProbeRules() {
    XCTAssertTrue(
      SmartInsertPolicy.isEligiblePhysicalClick(
        action: .leftClick, modifiers: [], topmostLayer: 0, bundleIdentifier: "com.apple.Notes",
        flashBundleIdentifier: "com.flash.app", hitsFlashWindow: false, pointIsInMenuBar: false,
        statusBarYieldsToNativeMenuBar: false))
    XCTAssertTrue(
      SmartInsertPolicy.isEligiblePhysicalClick(
        action: .doubleClick, modifiers: [], topmostLayer: 3, bundleIdentifier: "com.apple.finder",
        flashBundleIdentifier: "com.flash.app", hitsFlashWindow: false, pointIsInMenuBar: false,
        statusBarYieldsToNativeMenuBar: false))
    XCTAssertFalse(
      SmartInsertPolicy.isEligiblePhysicalClick(
        action: .leftClick, modifiers: .command, topmostLayer: 0,
        bundleIdentifier: "com.apple.Notes", flashBundleIdentifier: "com.flash.app",
        hitsFlashWindow: false, pointIsInMenuBar: false, statusBarYieldsToNativeMenuBar: false))
    XCTAssertFalse(
      SmartInsertPolicy.isEligiblePhysicalClick(
        action: .rightClick, modifiers: [], topmostLayer: 0, bundleIdentifier: "com.apple.Notes",
        flashBundleIdentifier: "com.flash.app", hitsFlashWindow: false, pointIsInMenuBar: false,
        statusBarYieldsToNativeMenuBar: false))
    XCTAssertFalse(
      SmartInsertPolicy.isEligiblePhysicalClick(
        action: .leftClick, modifiers: [], topmostLayer: 0, bundleIdentifier: "com.apple.dock",
        flashBundleIdentifier: "com.flash.app", hitsFlashWindow: false, pointIsInMenuBar: false,
        statusBarYieldsToNativeMenuBar: false))
    XCTAssertFalse(
      SmartInsertPolicy.isEligiblePhysicalClick(
        action: .leftClick, modifiers: [], topmostLayer: 0, bundleIdentifier: "com.flash.app",
        flashBundleIdentifier: "com.flash.app", hitsFlashWindow: false, pointIsInMenuBar: false,
        statusBarYieldsToNativeMenuBar: false))
    XCTAssertFalse(
      SmartInsertPolicy.isEligiblePhysicalClick(
        action: .leftClick, modifiers: [], topmostLayer: 0, bundleIdentifier: "com.apple.Notes",
        flashBundleIdentifier: "com.flash.app", hitsFlashWindow: true, pointIsInMenuBar: false,
        statusBarYieldsToNativeMenuBar: false))
    XCTAssertFalse(
      SmartInsertPolicy.isEligiblePhysicalClick(
        action: .leftClick, modifiers: [], topmostLayer: 0, bundleIdentifier: "com.apple.Notes",
        flashBundleIdentifier: "com.flash.app", hitsFlashWindow: false, pointIsInMenuBar: true,
        statusBarYieldsToNativeMenuBar: false))
    XCTAssertFalse(
      SmartInsertPolicy.isEligiblePhysicalClick(
        action: .leftClick, modifiers: [], topmostLayer: 0, bundleIdentifier: "com.apple.Notes",
        flashBundleIdentifier: "com.flash.app", hitsFlashWindow: false, pointIsInMenuBar: false,
        statusBarYieldsToNativeMenuBar: true))
    for rejectedLayer in [17, 18, 19, 20, 21, 24, 25] {
      XCTAssertFalse(
        SmartInsertPolicy.isEligiblePhysicalClick(
          action: .leftClick, modifiers: [], topmostLayer: rejectedLayer,
          bundleIdentifier: "com.flash.native-fixture", flashBundleIdentifier: "com.flash.app",
          hitsFlashWindow: false, pointIsInMenuBar: false, statusBarYieldsToNativeMenuBar: false),
        "layer \(rejectedLayer) must stay NORMAL")
    }
    XCTAssertFalse(
      SmartInsertPolicy.isEligiblePhysicalClick(
        action: .leftClick, modifiers: [], topmostLayer: nil, bundleIdentifier: nil,
        flashBundleIdentifier: "com.flash.app", hitsFlashWindow: false, pointIsInMenuBar: false,
        statusBarYieldsToNativeMenuBar: false))

    // Probe rules: direct editable hit wins; links never enter; unchanged
    // pre-focused element never enters; newly-focused editable element enters.
    XCTAssertTrue(
      SmartInsertPolicy.shouldEnterInsertAfterProbe(
        hitEditable: true, hitWasLink: false, beforeFocusedPresent: true,
        afterFocusedPresent: true, afterFocusedEditable: true, isSameElement: true))
    XCTAssertFalse(
      SmartInsertPolicy.shouldEnterInsertAfterProbe(
        hitEditable: false, hitWasLink: true, beforeFocusedPresent: true,
        afterFocusedPresent: true, afterFocusedEditable: true, isSameElement: false))
    XCTAssertFalse(
      SmartInsertPolicy.shouldEnterInsertAfterProbe(
        hitEditable: false, hitWasLink: false, beforeFocusedPresent: true,
        afterFocusedPresent: true, afterFocusedEditable: true, isSameElement: true))
    XCTAssertTrue(
      SmartInsertPolicy.shouldEnterInsertAfterProbe(
        hitEditable: false, hitWasLink: false, beforeFocusedPresent: true,
        afterFocusedPresent: true, afterFocusedEditable: true, isSameElement: false))
    XCTAssertFalse(
      SmartInsertPolicy.shouldEnterInsertAfterProbe(
        hitEditable: false, hitWasLink: false, beforeFocusedPresent: true,
        afterFocusedPresent: true, afterFocusedEditable: false, isSameElement: false))
  }

  func testSmartInsertPolicyTypingCommandRules() {
    for cmd in [
      URLCommand.find, .tabNew, .urlEdit, .focusInput, .paneSplitVertical, .paneSplitHorizontal,
    ] {
      XCTAssertEqual(SmartInsertPolicy.commandBehavior(for: cmd), .immediate, "\(cmd)")
    }
    XCTAssertEqual(
      SmartInsertPolicy.commandBehavior(for: .windowNew(private: false)), .browserTerminalOrProbe)
    XCTAssertEqual(
      SmartInsertPolicy.commandBehavior(for: .windowNew(private: true)), .browserTerminalOrProbe)
    for nonTyping in [
      URLCommand.tabNext, .tabPrev, .tabClose, .tabReopen, .historyBack, .historyForward,
      .reload(force: false), .paste(register: nil, after: true), .undo, .redo, .findNext,
      .findPrevious, .scroll(.down),
    ] {
      XCTAssertEqual(SmartInsertPolicy.commandBehavior(for: nonTyping), .none, "\(nonTyping)")
    }

    XCTAssertTrue(SmartInsertPolicy.commandSucceeded(.performed))
    XCTAssertTrue(SmartInsertPolicy.commandSucceeded(.chordSent))
    XCTAssertFalse(SmartInsertPolicy.commandSucceeded(.failed))
    XCTAssertFalse(SmartInsertPolicy.commandSucceeded(.unavailable))
    XCTAssertFalse(SmartInsertPolicy.commandSucceeded(.noTarget))
    XCTAssertFalse(SmartInsertPolicy.commandSucceeded(.refused))

    XCTAssertTrue(
      SmartInsertPolicy.windowNewEntersInsertImmediately(bundleID: "com.mitchellh.ghostty"))
    XCTAssertFalse(
      SmartInsertPolicy.windowNewEntersInsertImmediately(bundleID: "com.example.random"))
  }

  func testProbeCancellationBumpsTokenOnKeyModeAndOtherAppChange() {
    let delegate = delegate()
    delegate.postClickInsertProbePID = 100
    let before = delegate.postClickInsertProbeToken
    // Same PID activation (e.g. clicking a background window) keeps the probe alive.
    delegate.cancelPostClickInsertProbeIfAppChanged(to: 100)
    XCTAssertEqual(delegate.postClickInsertProbeToken, before)
    // Switching to another PID cancels immediately.
    delegate.cancelPostClickInsertProbeIfAppChanged(to: 200)
    XCTAssertNotEqual(delegate.postClickInsertProbeToken, before)
    let afterApp = delegate.postClickInsertProbeToken
    delegate.cancelPostClickInsertProbe(reason: "key")
    XCTAssertNotEqual(delegate.postClickInsertProbeToken, afterApp)
  }
}

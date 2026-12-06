import AppKit
import Carbon.HIToolbox
import FlashCore
import FlashProviders

/// The resident's answers to `flash resident status` and `flash resident doctor`, and `:doctor`.
extension AppDelegate {
  func statusReport() -> FlashStatusReport {
    let info = Bundle.main.infoDictionary ?? [:]
    let secure = IsSecureEventInputEnabled()
    noteSecureInput(secure)
    let sessionRunning = hintSession.isActive || activationInFlight
    let modules = moduleRegistry.report()
    return FlashStatusReport(
      version: info["CFBundleShortVersionString"] as? String ?? "unknown",
      build: info["CFBundleVersion"] as? String ?? "unknown",
      mode: FlashStatusReport.modeName(modeStore.mode),
      mappingScope: mappings.appliedScope.name,
      hintSession: FlashStatusReport.hintSessionPhase(
        route: hintSession.keyRoute, active: hintSession.isActive,
        discovering: activationInFlight),
      focusedApp: lastFocusedApplicationPID.flatMap {
        NSRunningApplication(processIdentifier: $0)?.bundleIdentifier
      },
      frontmostApp: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
      flashActive: NSRunningApplication.current.isActive,
      accessibility: PermissionCheck.isAccessibilityTrusted,
      capture: FlashStatusReport.capture(
        tapInstalled: keyboardCaptureTap != nil, secureInputEnabled: secure,
        session: sessionRunning ? hintSession.capture : nil),
      chordRouting: FlashStatusReport.chordRouting(
        keyboardCaptureTap?.isEnabled == true ? modifiedChordDecision() : nil),
      heldModifiers: FlashStatusReport.modifierNames(
        CGEventSource.flagsState(.combinedSessionState)),
      secureInput: secure,
      globalChords: mappings.registeredHotkeys,
      inputSource: keyboardLayoutMonitor.state.inputSourceID,
      keyboardLayout: config.app.keyboardLayout,
      referenceLayout: keyboardLayoutMonitor.state.reference.table?.sourceID,
      configPath: ConfigLoader.resolvePath(environment: ProcessInfo.processInfo.environment).path,
      configDiagnostics: config.loadingDiagnostics.count,
      plugins: FlashStatusReport.PluginCounts(pluginManager.statusBarInfos()),
      statusBar: statusBarVisible,
      autostart: config.app.autostart,
      activeModules: modules.active,
      dormantModules: modules.dormant,
      hints: hintActivationStats.summaries)
  }

  /// Gather the doctor's inputs — the main-thread state here, the slow
  /// probes (IORegistry, code signature, plugin sandbox compiles) on a
  /// background queue — and complete on the main thread.
  func runDoctor(completion: @escaping (Doctor.Report) -> Void) {
    let configPath = ConfigLoader.resolvePath(environment: ProcessInfo.processInfo.environment)
      .path
    let secure = IsSecureEventInputEnabled()
    noteSecureInput(secure)
    let reference = keyboardLayoutMonitor.state.reference
    let base = Doctor.Inputs(
      accessibilityTrusted: PermissionCheck.isAccessibilityTrusted,
      tapInstalled: keyboardCaptureTap != nil,
      secureInputEnabled: secure,
      signature: .unknown,
      otherResidents: DoctorProbe.otherResidents(),
      configPath: configPath,
      configDiagnostics: ConfigCheck.lines(config.loadingDiagnostics, file: configPath),
      refusedHotkeys: mappings.refusedHotkeys,
      hintKeys: config.resolvedAlphabet.chars,
      gridKeys: Array(config.resolvedMouseGridKeys.joined()),
      readLayout: reference.table ?? InputSources.currentLayout(),
      missingKeyboardLayout: reference.missingSourceID,
      hintActivations: hintActivationStats.summaries,
      popupCommands: config.terminalPopups.compactMapValues { definition in
        StatusTerminalRegistry.configuration(
          for: definition, environment: FlashProcessEnvironment.shared.environment
        ).command.first
      },
      popupPath: FlashProcessEnvironment.shared.environment["PATH"],
      statusSegmentsRead: config.statusSegmentsRead(),
      statusSegmentsDeclared: pluginManager.declaredStatusSegments(),
      enabledPlugins: config.plugins.enabled.map(Set.init),
      installedPlugins: PluginRepository.officialPluginIDs(),
      refusedLinkSchemes: overlay.statusLinkOpener.refusedSchemes,
      telemetryReceiver: Doctor.TelemetryReceiverState(
        enabled: config.telemetry.receiver.enabled, port: config.telemetry.receiver.port,
        hasToken: !config.telemetry.receiver.token.isEmpty,
        monitorsRunOnReceivedMetrics: config.monitorsRunOnReceivedMetrics()),
      modules: moduleRegistry.report())
    let statuses = pluginManager.pluginStatuses()
    let declaredPermissions = pluginManager.declaredPermissions()
    let ocrFallbackEnabled = config.hints.ocrFallback
    let dictationConfig = config.dictation
    let bundleURL = Bundle.main.bundleURL
    let managerForDoctor = pluginManager
    DispatchQueue.global(qos: .userInitiated).async {
      var inputs = base
      if secure { inputs.secureInputHolders = DoctorProbe.secureInputHolders() }
      inputs.signature = DoctorProbe.signature(bundleURL: bundleURL)
      let sem = DispatchSemaphore(value: 0)
      nonisolated(unsafe) var doctorReplies: [String: ProtocolV1.DoctorCheckReply] = [:]
      managerForDoctor.runDoctorChecks { replies in
        doctorReplies = replies
        sem.signal()
      }
      _ = sem.wait(timeout: .now() + .milliseconds(PluginProtocol.doctorDeadlineMs + 250))
      inputs.plugins = PluginDoctor.run(statuses: statuses, doctorReplies: doctorReplies)
      // Only asks whether each grant exists; nothing here prompts or uses one.
      if ocrFallbackEnabled {
        inputs.ocrScreenRecording = Doctor.OCRScreenRecordingState(
          enabled: true, granted: CGPreflightScreenCaptureAccess())
      }
      inputs.pluginPermissions = declaredPermissions.keys
        .sorted { $0.rawValue < $1.rawValue }
        .map { permission in
          Doctor.PluginPermissionState(
            permission: permission, granted: permission.isGranted,
            plugins: declaredPermissions[permission] ?? [])
        }
      if dictationConfig.enabled {
        let baseInputs = inputs
        let postProcessor = PluginDictationPostProcessor(pluginManager: self.pluginManager)
        // Called on main alone: the hop below is what confines it.
        nonisolated(unsafe) let finishDoctor = completion
        Task(priority: .userInitiated) {
          let microphone = SystemMicrophoneAuthorizer().authorizationStatus()
          let pipeline = DictationPipeline(
            config: dictationConfig.pipelineConfig, postProcessor: postProcessor)
          let health = await pipeline.healthCheck()
          var fullInputs = baseInputs
          fullInputs.dictation = Doctor.DictationState(
            enabled: true,
            microphone: microphone,
            models: health.models,
            asrSupportedOnOS: health.asrSupportedOnOS,
            enhance: dictationConfig.enhance,
            llmStatus: health.llmStatus)
          let report = Doctor.run(fullInputs)
          DispatchQueue.main.async { finishDoctor(report) }
        }
        return
      }
      let report = Doctor.run(inputs)
      DispatchQueue.main.async { completion(report) }
    }
  }

  /// `:doctor`: the full report goes to the log, a summary to a banner.
  func runDoctorCommand() {
    runDoctor { [weak self] report in
      for line in report.lines {
        FlashLog.info("[doctor] \(line)")
      }
      let summary =
        report.issues == 0
        ? "doctor: no issues" + (report.warnings == 0 ? "" : ", \(report.warnings) warning(s)")
        : "doctor: \(report.issues) issue(s) — run flash resident doctor for details"
      self?.overlay.displayBanner(summary, durationMs: 4000)
    }
  }
}

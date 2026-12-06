import AppKit
import CoreGraphics
import FlashCore
import Foundation
import XCTest
import os

@testable import FlashProviders

final class VoiceProviderTests: XCTestCase {

  // MARK: - VoiceModelPaths

  func testModelPathsValidationReportsMissingFiles() throws {
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-voice-missing-\(UUID().uuidString)", isDirectory: true)
    let paths = VoiceModelPaths(modelDir: tempRoot.path)
    let report = paths.validate()

    XCTAssertFalse(report.parakeetReady)
    XCTAssertFalse(report.sileroVADReady)
    XCTAssertFalse(report.allModelsReady)
    XCTAssertEqual(report.missingRequiredFiles.count, 5)
    XCTAssertEqual(
      report.missingOptionalFiles, ["silero-vad/silero-vad-unified-256ms-v6.2.1.mlmodelc"])
    XCTAssertEqual(report.missingFiles.count, 6)
  }

  func testModelPathsValidationAcceptsCompleteLayoutAndOptionalSilero() throws {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory
      .appendingPathComponent("flash-voice-valid-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: tempRoot) }

    let paths = VoiceModelPaths(modelDir: tempRoot.path)
    for bundle in [paths.preprocessorURL, paths.encoderURL, paths.decoderURL, paths.jointURL] {
      try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
    }
    try Data("{}".utf8).write(to: paths.vocabURL)

    let withoutSilero = paths.validate()
    XCTAssertTrue(withoutSilero.parakeetReady)
    XCTAssertFalse(withoutSilero.sileroVADReady)
    XCTAssertFalse(withoutSilero.allModelsReady)
    XCTAssertTrue(withoutSilero.missingRequiredFiles.isEmpty)
    XCTAssertEqual(
      withoutSilero.missingOptionalFiles,
      ["silero-vad/silero-vad-unified-256ms-v6.2.1.mlmodelc"])

    try fm.createDirectory(at: paths.sileroVADURL, withIntermediateDirectories: true)
    let complete = paths.validate()
    XCTAssertTrue(complete.parakeetReady)
    XCTAssertTrue(complete.sileroVADReady)
    XCTAssertTrue(complete.allModelsReady)
    XCTAssertTrue(complete.missingFiles.isEmpty)
  }

  // MARK: - VoiceTextNormalizer

  func testDetokenizeHandlesSentencePieceAndParakeetLeadingSpacesAndSpecialTokens() {
    let sentencePiece = [
      "<|startoftranscript|>", "<|fr|>", "<unk>", "<pad>", "<|spltoken29|>",
      "\u{2581}Bonjour", ",", "\u{2581}c", "'", "\u{2581}est", "\u{2581}l", "'", "\u{2581}école",
      "\u{2581}d", " '", "accord", "!",
    ]
    XCTAssertEqual(
      VoiceTextNormalizer.detokenize(sentencePiece),
      "Bonjour, c'est l'école d'accord!")

    let parakeetSpaces = [
      "<|nospeech|>", " Hello", " ", "world", " ,", " today", " (", " M4", " Pro", " )", ".",
    ]
    XCTAssertEqual(
      VoiceTextNormalizer.detokenize(parakeetSpaces),
      "Hello world, today (M4 Pro).")

    let frenchApostrophes = [
      " aujourd", "'", " hui", " qu", "'", " il", " parle", " avec", " j", "’", " ai",
    ]
    XCTAssertEqual(
      VoiceTextNormalizer.detokenize(frenchApostrophes),
      "aujourd'hui qu'il parle avec j’ai")
  }

  func testStitchOverlapDeduplicatesCleanAndCutoffBoundaries() {
    // Clean multi-word overlap with synthetic trailing period at seam.
    XCTAssertEqual(
      VoiceTextNormalizer.stitchOverlap(
        previous: "We need to deploy now.",
        next: "Deploy now before noon."),
      "We need to deploy now before noon.")

    // French accented overlap preserves accents cleanly.
    XCTAssertEqual(
      VoiceTextNormalizer.stitchOverlap(
        previous: "Je vais à l'école demain",
        next: "l'école demain matin."),
      "Je vais à l'école demain matin.")

    // Genuine sentence break inside overlap keeps punctuation.
    XCTAssertEqual(
      VoiceTextNormalizer.stitchOverlap(
        previous: "J'adore le café.",
        next: "Le café. Et le thé."),
      "J'adore le café. Et le thé.")

    // Cut-off partial word at end of previous chunk.
    XCTAssertEqual(
      VoiceTextNormalizer.stitchOverlap(
        previous: "I went to the supermar",
        next: "to the supermarket today"),
      "I went to the supermarket today")

    // Cut-off partial word at start of next chunk.
    XCTAssertEqual(
      VoiceTextNormalizer.stitchOverlap(
        previous: "I went to the market",
        next: "et to the market today"),
      "I went to the market today")

    // stitchChunks only runs overlap deduplication when `hasOverlapPrefix == true`.
    let chunks = [
      VoiceChunkResult(
        chunkIndex: 0,
        text: "First sentence done.",
        audioDurationMs: 5_000,
        inferenceDurationMs: 40,
        hasOverlapPrefix: false),
      VoiceChunkResult(
        chunkIndex: 1,
        text: "done. Second sentence",
        audioDurationMs: 5_000,
        inferenceDurationMs: 40,
        hasOverlapPrefix: false),
      VoiceChunkResult(
        chunkIndex: 2,
        text: "Second sentence continues here.",
        audioDurationMs: 5_000,
        inferenceDurationMs: 40,
        hasOverlapPrefix: true),
    ]
    XCTAssertEqual(
      VoiceTextNormalizer.stitchChunks(chunks),
      "First sentence done. done. Second sentence continues here.")
  }

  func testNFCUnicodeAwareReplacementsAndVocabularyDoNotSplitAccentedFrenchWords() {
    // NFD decomposed accents (`e\u{0301}`, `a\u{0300}`) must normalize to NFC and match cleanly.
    let nfdInput =
      "Je bois du cafe a\u{0300} l'e\u{0301}te\u{0301} avec ma cafetie\u{0300}re et les e\u{0301}te\u{0301}s."
    let replaced = VoiceTextNormalizer.applyReplacementsAndVocabulary(
      nfdInput,
      replacements: [
        "cafe": "café",
        "été": "Été",
      ],
      vocabulary: [])

    XCTAssertEqual(
      replaced,
      "Je bois du café à l'Été avec ma cafetière et les étés.".precomposedStringWithCanonicalMapping
    )

    // Longest-match-first + exact casing from vocabulary, without breaking accented neighbors.
    let bilingual = "j'utilise fluidaudio avec parakeet ultra et parakeet à montréal sur coreml"
    let fixed = VoiceTextNormalizer.applyReplacementsAndVocabulary(
      bilingual,
      replacements: [:],
      vocabulary: ["FluidAudio", "Parakeet", "Parakeet Ultra", "Montréal", "CoreML"])

    XCTAssertEqual(
      fixed,
      "j'utilise FluidAudio avec Parakeet Ultra et Parakeet à Montréal sur CoreML")
  }

  // MARK: - VoiceAudioChunker

  func testChunkerSkipsPureSilenceRecording() {
    var chunker = VoiceAudioChunker()
    let silentFrame = [Float](repeating: 0, count: 4_096)

    for _ in 0..<20 {
      let sealed = chunker.append(samples: silentFrame, speechProbability: 0.05)
      XCTAssertTrue(sealed.isEmpty)
    }
    XCTAssertEqual(chunker.state, .awaitingSpeech)
    XCTAssertTrue(chunker.flush().isEmpty)
  }

  func testChunkerTrimsLeadingAndTrailingSilence() {
    let config = VoiceAudioChunker.Configuration(
      preRollSamples: 1_600,
      postSpeechPaddingSamples: 1_600,
      pauseSplitSilenceSamples: 6_400,
      minSpeechForPauseSplitSamples: 64_000)
    var chunker = VoiceAudioChunker(config: config)

    let silenceFrame = [Float](repeating: 0, count: 4_000)  // 250 ms
    let speechFrame = [Float](repeating: 0.5, count: 4_000)  // 250 ms

    // 2.0 s leading silence
    for _ in 0..<8 {
      XCTAssertTrue(chunker.append(samples: silenceFrame, speechProbability: 0.05).isEmpty)
    }
    // 1.0 s speech
    for _ in 0..<4 {
      XCTAssertTrue(chunker.append(samples: speechFrame, speechProbability: 0.9).isEmpty)
    }
    // 2.0 s trailing silence (speech < 4 s, so no premature split)
    for _ in 0..<8 {
      XCTAssertTrue(chunker.append(samples: silenceFrame, speechProbability: 0.05).isEmpty)
    }

    let flushed = chunker.flush()
    XCTAssertEqual(flushed.count, 1)
    XCTAssertEqual(flushed[0].index, 0)
    XCTAssertFalse(flushed[0].hasOverlapPrefix)
    // Expected: 1600 pre-roll + 16000 speech + 1600 post-speech padding = 19200 (vs 80000 total input).
    XCTAssertEqual(flushed[0].samples.count, 19_200)
  }

  func testChunkerSplitsOnNaturalPauseAfterFourSecondsOfSpeech() {
    let config = VoiceAudioChunker.Configuration(
      preRollSamples: 0,
      postSpeechPaddingSamples: 1_600,
      pauseSplitSilenceSamples: 6_400,  // 400 ms
      minSpeechForPauseSplitSamples: 64_000)  // 4.0 s
    var chunker = VoiceAudioChunker(config: config)

    let speech1s = [Float](repeating: 0.4, count: 16_000)
    let silence200ms = [Float](repeating: 0, count: 3_200)

    // 4.0 s speech -> no split yet
    for _ in 0..<4 {
      XCTAssertTrue(chunker.append(samples: speech1s, speechProbability: 0.95).isEmpty)
    }
    // 200 ms silence -> still < 400 ms
    XCTAssertTrue(chunker.append(samples: silence200ms, speechProbability: 0.1).isEmpty)
    // Another 200 ms silence -> total 400 ms >= 400 ms -> seals chunk 0!
    let sealed = chunker.append(samples: silence200ms, speechProbability: 0.1)
    XCTAssertEqual(sealed.count, 1)
    XCTAssertEqual(sealed[0].index, 0)
    XCTAssertFalse(sealed[0].hasOverlapPrefix)
    XCTAssertEqual(sealed[0].samples.count, 64_000 + 1_600)
    XCTAssertEqual(chunker.state, .awaitingSpeech)

    // Trailing silence after pause split produces no empty chunk on flush.
    XCTAssertTrue(chunker.append(samples: silence200ms, speechProbability: 0.05).isEmpty)
    XCTAssertTrue(chunker.flush().isEmpty)
  }

  func testChunkerSplitsAtSoftLimitWithOneSecondOverlapAndFlushesTailCleanly() {
    let config = VoiceAudioChunker.Configuration(
      preRollSamples: 0,
      postSpeechPaddingSamples: 0,
      pauseSplitSilenceSamples: 6_400,
      minSpeechForPauseSplitSamples: 64_000,
      softLimitSamples: 216_000,  // 13.5 s
      overlapSamples: 16_000)  // 1.0 s
    var chunker = VoiceAudioChunker(config: config)

    // Feed 15.0 s of continuously indexed speech in 0.5 s (8000-sample) steps.
    var sealed: [VoiceAudioChunker.SealedChunk] = []
    for step in 0..<30 {
      let base = Float(step * 8_000)
      let frame = (0..<8_000).map { base + Float($0) }
      sealed.append(contentsOf: chunker.append(samples: frame, speechProbability: 0.95))
    }

    // 13.5 s = 27 steps -> chunk 0 sealed during streaming; remaining 1.5 s buffered.
    XCTAssertEqual(sealed.count, 1)
    XCTAssertEqual(sealed[0].index, 0)
    XCTAssertFalse(sealed[0].hasOverlapPrefix)
    XCTAssertEqual(sealed[0].samples.count, 216_000)
    XCTAssertEqual(sealed[0].samples.first, 0)
    XCTAssertEqual(sealed[0].samples.last, 215_999)

    let flushed = chunker.flush()
    XCTAssertEqual(flushed.count, 1)
    XCTAssertEqual(flushed[0].index, 1)
    XCTAssertTrue(flushed[0].hasOverlapPrefix)
    // 1.0 s overlap (16_000) + 1.5 s new speech (24_000) = 40_000 samples.
    XCTAssertEqual(flushed[0].samples.count, 40_000)
    // First 16_000 samples of chunk 1 must exactly equal the last 16_000 samples of chunk 0!
    XCTAssertEqual(flushed[0].samples.first, 200_000)
    XCTAssertEqual(flushed[0].samples.last, 239_999)
    XCTAssertEqual(
      Array(flushed[0].samples.prefix(16_000)),
      Array(sealed[0].samples.suffix(16_000)))
  }

  func testChunkerDoesNotEmitDuplicateOverlapChunkIfStoppedRightAtSoftLimit() {
    let config = VoiceAudioChunker.Configuration(
      preRollSamples: 0,
      softLimitSamples: 216_000,
      overlapSamples: 16_000)
    var chunker = VoiceAudioChunker(config: config)

    let exactChunk = [Float](repeating: 0.3, count: 216_000)
    let sealed = chunker.append(samples: exactChunk, speechProbability: 0.95)
    XCTAssertEqual(sealed.count, 1)
    XCTAssertTrue(chunker.flush().isEmpty)
  }

  // MARK: - SileroVAD Energy Fallback

  func testSileroVADEnergyFallbackWhenModelBundleIsMissing() async throws {
    let missingURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("missing-silero-\(UUID().uuidString).mlmodelc", isDirectory: true)
    let vad = SileroVAD(modelURL: missingURL, energyFallbackThresholdRMS: 0.02)
    XCTAssertEqual(vad.id, "silero_vad")
    XCTAssertEqual(vad.locality, .local)
    XCTAssertEqual(vad.capabilities, [.vad])
    try await vad.prewarm()

    XCTAssertFalse(vad.isUsingCoreML)

    let silenceProb = try vad.speechProbability(for: [Float](repeating: 0, count: 4_096))
    XCTAssertEqual(silenceProb, 0, accuracy: 1e-5)

    let loudTone = (0..<4_096).map { idx in
      0.3 * sinf(2 * .pi * 440 * Float(idx) / Float(VoiceAudioFormat.sampleRate))
    }
    let speechProb = try vad.speechProbability(for: loudTone)
    XCTAssertGreaterThan(speechProb, 0.5)
  }

  // MARK: - DictationPipeline End-to-End Streaming Orchestration

  func testDictationPipelineTranscribesSealedChunksInBackgroundDuringRecordingAndStitches()
    async throws
  {
    let chunk0Started = expectation(
      description: "chunk 0 transcribed while session is still active")
    let vad = MockVADProvider()
    let stt = MockSTTProvider(
      transcriptsByCall: [
        0: "Je bois du cafe à l'école",
        1: "à l'école avec fluidaudio",
      ],
      onChunkStart: { index in
        if index == 0 {
          chunk0Started.fulfill()
        }
      })
    let postProcessor = MockPostProcessor(transform: { raw in
      TranscriptPolishResult(text: "\(raw)!", wasEnhanced: true, durationMs: 12.5)
    })

    // Small soft-limit so we trigger an overlapped soft split during streaming quickly.
    let chunkerConfig = VoiceAudioChunker.Configuration(
      preRollSamples: 0,
      postSpeechPaddingSamples: 0,
      pauseSplitSilenceSamples: 8_192,
      minSpeechForPauseSplitSamples: 64_000,
      softLimitSamples: 12_288,  // 3 Silero frames
      overlapSamples: 4_096)  // 1 Silero frame overlap

    let config = DictationPipelineConfig(
      enhance: true,
      vocabulary: ["FluidAudio"],
      replacements: ["cafe": "café"])
    let pipeline = DictationPipeline(
      config: config,
      vad: vad,
      stt: stt,
      postProcessor: postProcessor,
      chunkerConfig: chunkerConfig)

    try await pipeline.prewarm()
    XCTAssertEqual(vad.prewarmCount, 1)
    let sttWarmed = await stt.prewarmCount
    XCTAssertEqual(sttWarmed, 1)

    pipeline.beginSession()
    XCTAssertTrue(pipeline.isSessionActive)

    let silenceLevel = pipeline.appendAudio([Float](repeating: 0, count: 1_024))
    XCTAssertEqual(silenceLevel, 0, accuracy: 1e-5)

    // Push 3 loud frames (12,288 samples) -> seals chunk 0 immediately while recording!
    let loudFrame = (0..<4_096).map { idx in
      0.35 * sinf(2 * .pi * 300 * Float(idx) / Float(VoiceAudioFormat.sampleRate))
    }
    for _ in 0..<3 {
      let level = pipeline.appendAudio(loudFrame)
      XCTAssertGreaterThan(level, 0.5)
    }

    // Prove chunk 0 starts transcribing BEFORE `finishSession()` is called!
    await fulfillment(of: [chunk0Started], timeout: 2.0)
    XCTAssertTrue(pipeline.isSessionActive)

    // User continues speaking 1 more frame before stopping.
    _ = pipeline.appendAudio(loudFrame)

    let result = try await pipeline.finishSession()
    XCTAssertFalse(pipeline.isSessionActive)

    XCTAssertEqual(result.chunks.count, 2)
    XCTAssertFalse(result.chunks[0].hasOverlapPrefix)
    XCTAssertTrue(result.chunks[1].hasOverlapPrefix)
    XCTAssertEqual(result.rawText, "Je bois du café à l'école avec FluidAudio")
    XCTAssertEqual(result.finalText, "Je bois du café à l'école avec FluidAudio!")
    XCTAssertTrue(result.enhanced)
    XCTAssertNil(result.enhancementFallbackReason)
    XCTAssertGreaterThan(result.timings.audioDurationMs, 0)
    XCTAssertGreaterThanOrEqual(result.timings.totalFinishMs, 0)

    let llmPrewarms = await postProcessor.prewarmCount
    XCTAssertEqual(llmPrewarms, 1)
  }

  func testDictationPipelineSkipsLLMOnPureSilenceAndSupportsCancellation() async throws {
    let vad = MockVADProvider()
    let stt = MockSTTProvider(transcriptsByCall: [:])
    let postProcessor = MockPostProcessor()
    let pipeline = DictationPipeline(
      config: DictationPipelineConfig(enhance: true),
      vad: vad,
      stt: stt,
      postProcessor: postProcessor)

    // 1. Pure silence session returns empty text and skips post-processor.
    pipeline.beginSession()
    _ = pipeline.appendAudio([Float](repeating: 0, count: 8_192))
    let silentResult = try await pipeline.finishSession()
    XCTAssertEqual(silentResult.rawText, "")
    XCTAssertEqual(silentResult.finalText, "")
    XCTAssertFalse(silentResult.enhanced)
    XCTAssertTrue(silentResult.chunks.isEmpty)
    let polishCalls = await postProcessor.polishCallCount
    XCTAssertEqual(polishCalls, 0)

    // 2. Cancel drops active session cleanly.
    pipeline.beginSession()
    XCTAssertTrue(pipeline.isSessionActive)
    _ = pipeline.appendAudio([Float](repeating: 0.4, count: 4_096))
    pipeline.cancelSession()
    XCTAssertFalse(pipeline.isSessionActive)

    do {
      _ = try await pipeline.finishSession()
      XCTFail("Expected sessionNotActive after cancelSession")
    } catch let error as DictationPipelineError {
      XCTAssertEqual(error, .sessionNotActive)
    }

    // 3. Health report aggregates provider health when enabled.
    let health = await pipeline.healthCheck()
    XCTAssertEqual(health.stt.available, true)
    XCTAssertEqual(health.vad?.available, true)
    XCTAssertEqual(health.llm?.available, true)
  }

  // MARK: - Protocol Composition (One Multi-Capability Provider Across OCR + STT + LLM)

  func testSingleMultiCapabilityProviderPlugsIntoBothOCRHintSourceAndDictationPipeline()
    async throws
  {
    let multi = MultiCapabilityProvider()
    XCTAssertEqual(multi.id, "unified_multimodal")
    XCTAssertEqual(multi.locality, .local)
    XCTAssertEqual(multi.capabilities, [.ocr, .stt, .llm])
    let health = await multi.healthCheck()
    XCTAssertTrue(health.available)

    // 1. Plug the unified provider into OCRHintSource as an `OCRProvider`.
    let windowFrame = CGRect(x: 0, y: 0, width: 1000, height: 600)
    let ocrSource = OCRHintSource(
      isEnabled: true,
      provider: multi,
      permissionCheck: { true },
      secureInputCheck: { false })
    XCTAssertEqual(ocrSource.providerID, "unified_multimodal")
    XCTAssertEqual(ocrSource.providerLocality, .local)

    let context = AppContext(
      bundleIdentifier: "com.example.Canvas",
      processID: getpid(),
      runningApp: NSRunningApplication.current,
      frontWindowFrame: windowFrame,
      allScreensFrame: windowFrame,
      displays: [AppContext.Display(frame: windowFrame, scale: 2.0)],
      activeWindowNumber: 99,
      visibleRegions: [windowFrame])
    let ocrTargets = try await ocrSource.recognizeTargetsAsync(context: context)
    XCTAssertEqual(ocrTargets.count, 1)
    XCTAssertEqual(ocrTargets.first?.accessibilityLabel, "Launch")

    // 2. Plug the exact same instance into DictationPipeline as BOTH `STTProvider` and
    //    `DictationPostProcessor` (with optional `vad: nil`, verifying energy fallback).
    let pipeline = DictationPipeline(
      config: DictationPipelineConfig(enhance: true),
      vad: nil,
      stt: multi,
      postProcessor: multi)
    try await pipeline.prewarm()
    pipeline.beginSession()
    let speech = (0..<4_096).map { idx in
      0.35 * sinf(2 * .pi * 440 * Float(idx) / Float(VoiceAudioFormat.sampleRate))
    }
    _ = pipeline.appendAudio(speech)
    let dictation = try await pipeline.finishSession()

    XCTAssertEqual(dictation.rawText, "deploy flash now")
    XCTAssertEqual(dictation.finalText, "Deploy Flash now.")
    XCTAssertTrue(dictation.enhanced)

    let pipelineHealth = await pipeline.healthCheck()
    XCTAssertNil(pipelineHealth.vad)
    XCTAssertTrue(pipelineHealth.stt.available)
    XCTAssertEqual(pipelineHealth.llm?.available, true)

    let counts = multi.counts
    XCTAssertEqual(counts.ocr, 1)
    XCTAssertEqual(counts.stt, 1)
    XCTAssertEqual(counts.llm, 1)
  }

  // MARK: - Live Local CoreML Sanity Check (Skipped Cleanly When Models Absent)

  func testLiveLocalCoreMLModelsLoadAndRun() async throws {
    let paths = VoiceModelPaths()
    let validation = paths.validate()
    guard ParakeetUltraSTT.isSupportedOnCurrentOS else {
      throw XCTSkip("Parakeet Ultra INT8 CoreML requires macOS 14.0+.")
    }
    guard validation.allModelsReady else {
      throw XCTSkip(
        "Local FluidAudio models not installed on this machine (missing: \(validation.missingFiles.joined(separator: ", ")))."
      )
    }

    let clock = ContinuousClock()

    // 1. Silero VAD real CoreML load + inference.
    let vad = SileroVAD(paths: paths)
    let vadWarmStart = clock.now
    try await vad.prewarm()
    let vadWarmMs = durationMillis(vadWarmStart.duration(to: clock.now))
    XCTAssertTrue(vad.isUsingCoreML)

    let silenceFrame = [Float](repeating: 0, count: VoiceAudioFormat.sileroFrameSamples)
    let sileroSilenceProb = try vad.speechProbability(for: silenceFrame)
    XCTAssertGreaterThanOrEqual(sileroSilenceProb, 0)
    XCTAssertLessThan(sileroSilenceProb, 0.5)

    let toneFrame = (0..<VoiceAudioFormat.sileroFrameSamples).map { idx in
      0.25 * sinf(2 * .pi * 220 * Float(idx) / Float(VoiceAudioFormat.sampleRate))
    }
    let sileroToneProb = try vad.speechProbability(for: toneFrame)
    XCTAssertGreaterThanOrEqual(sileroToneProb, 0)
    XCTAssertLessThanOrEqual(sileroToneProb, 1)
    vad.reset()

    // 2. Parakeet Ultra real CoreML 4-model load + ANE encoder + TDT greedy decode.
    let stt = ParakeetUltraSTT(paths: paths)
    let sttWarmStart = clock.now
    try await stt.prewarm()
    let sttWarmMs = durationMillis(sttWarmStart.duration(to: clock.now))
    let isLoaded = await stt.isLoaded
    XCTAssertTrue(isLoaded)

    let oneSecondSilence = [Float](repeating: 0, count: VoiceAudioFormat.sampleRate)
    let silenceResult = try await stt.transcribe(
      samples: oneSecondSilence,
      sampleRate: VoiceAudioFormat.sampleRate)
    XCTAssertGreaterThan(silenceResult.durationMs, 0)

    let oneSecondTone = (0..<VoiceAudioFormat.sampleRate).map { idx in
      0.2 * sinf(2 * .pi * 440 * Float(idx) / Float(VoiceAudioFormat.sampleRate))
    }
    let toneResult = try await stt.transcribe(
      samples: oneSecondTone,
      sampleRate: VoiceAudioFormat.sampleRate)
    XCTAssertGreaterThan(toneResult.durationMs, 0)

    print(
      String(
        format:
          "[VoiceProviderTests] Live CoreML OK — Silero prewarm: %.1f ms | Parakeet prewarm: %.1f ms | 1s silence STT: %.1f ms (tokens=%d) | 1s tone STT: %.1f ms (tokens=%d)",
        vadWarmMs,
        sttWarmMs,
        silenceResult.durationMs,
        silenceResult.tokenCount,
        toneResult.durationMs,
        toneResult.tokenCount))
  }

  private func durationMillis(_ duration: Duration) -> Double {
    let comps = duration.components
    return Double(comps.seconds) * 1_000.0 + Double(comps.attoseconds) / 1e15
  }
}

// MARK: - Deterministic Mock Providers & HTTP Stub

private final class MockVADProvider: VADProvider, Sendable {
  let id = "mock_vad"
  let locality: ExecutionLocality = .local
  private let counters = OSAllocatedUnfairLock<(prewarm: Int, reset: Int)>(initialState: (0, 0))

  var prewarmCount: Int { counters.withLock(\.prewarm) }
  var resetCount: Int { counters.withLock(\.reset) }

  func healthCheck() async -> ProviderHealth {
    ProviderHealth(available: true, locality: .local, detail: "mock vad ready")
  }

  func prewarm() async throws {
    counters.withLock { $0.prewarm += 1 }
  }

  func reset() {
    counters.withLock { $0.reset += 1 }
  }

  func speechProbability(for samples: [Float]) throws -> Float {
    VoiceAudioDSP.rms(samples) > 0.05 ? 0.95 : 0.02
  }
}

private actor MockSTTProvider: STTProvider {
  nonisolated let id = "mock_stt"
  nonisolated let locality: ExecutionLocality = .local
  private(set) var prewarmCount = 0
  private var callIndex = 0
  private let transcriptsByCall: [Int: String]
  private let onChunkStart: (@Sendable (Int) -> Void)?

  init(
    transcriptsByCall: [Int: String],
    onChunkStart: (@Sendable (Int) -> Void)? = nil
  ) {
    self.transcriptsByCall = transcriptsByCall
    self.onChunkStart = onChunkStart
  }

  func healthCheck() async -> ProviderHealth {
    ProviderHealth(available: true, locality: .local, detail: "mock stt ready")
  }

  func prewarm() async throws {
    prewarmCount += 1
  }

  func transcribe(samples: [Float], sampleRate: Int) async throws -> STTResult {
    let index = callIndex
    callIndex += 1
    onChunkStart?(index)
    let text = transcriptsByCall[index] ?? ""
    return STTResult(text: text, tokenCount: text.split(separator: " ").count, durationMs: 18.0)
  }
}

private actor MockPostProcessor: DictationPostProcessor {
  private(set) var prewarmCount = 0
  private(set) var polishCallCount = 0
  private let transform: (@Sendable (String) -> TranscriptPolishResult)?

  init(transform: (@Sendable (String) -> TranscriptPolishResult)? = nil) {
    self.transform = transform
  }

  func prewarm() async {
    prewarmCount += 1
  }

  func polish(raw: String, vocabulary: [String], timeoutMs: Int) async -> TranscriptPolishResult {
    polishCallCount += 1
    if let transform {
      return transform(raw)
    }
    return TranscriptPolishResult(text: raw, wasEnhanced: true, durationMs: 1.0)
  }

  func checkLLMStatus() async -> LLMServiceStatus? {
    LLMServiceStatus(
      reachable: true, modelAvailable: true, endpoint: "http://127.0.0.1:11434",
      model: "ministral-3:8b")
  }
}

/// Proves a single concrete provider can conform simultaneously to
/// `OCRProvider & STTProvider & DictationPostProcessor` and plug directly into
/// both `OCRHintSource` and `DictationPipeline`.
private final class MultiCapabilityProvider:
  OCRProvider, STTProvider, DictationPostProcessor, Sendable
{
  let id = "unified_multimodal"
  let locality: ExecutionLocality = .local
  let capabilities: Set<ProviderCapability> = [.ocr, .stt, .llm]

  private let state = OSAllocatedUnfairLock<(ocr: Int, stt: Int, llm: Int)>(
    initialState: (0, 0, 0))

  var counts: (ocr: Int, stt: Int, llm: Int) {
    state.withLock { $0 }
  }

  func healthCheck() async -> ProviderHealth {
    ProviderHealth(available: true, locality: .local, detail: "unified provider ready")
  }

  func prewarm() async {}

  func recognize(region: OCRCaptureRegion, options: OCROptions) async throws -> [OCRTextSpan] {
    state.withLock { $0.ocr += 1 }
    return [
      OCRTextSpan(
        text: "Launch",
        normalizedRect: CGRect(x: 0.2, y: 0.3, width: 0.15, height: 0.06),
        confidence: 0.99)
    ]
  }

  func transcribe(samples: [Float], sampleRate: Int) async throws -> STTResult {
    state.withLock { $0.stt += 1 }
    return STTResult(text: "deploy flash now", tokenCount: 3, durationMs: 10.0)
  }

  func polish(raw: String, vocabulary: [String], timeoutMs: Int) async -> TranscriptPolishResult {
    state.withLock { $0.llm += 1 }
    return TranscriptPolishResult(text: "Deploy Flash now.", wasEnhanced: true, durationMs: 8.0)
  }

  func checkLLMStatus() async -> LLMServiceStatus? {
    LLMServiceStatus(
      reachable: true, modelAvailable: true, endpoint: "http://127.0.0.1:11434",
      model: "unified")
  }
}

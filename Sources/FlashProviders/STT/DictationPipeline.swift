import Accelerate
import FlashCore
import Foundation
import os

// MARK: - Audio Format, Errors, Config & Model Paths

/// Audio format constants shared by the local voice pipeline.
public enum VoiceAudioFormat {
  public static let sampleRate = 16_000
  /// Parakeet Ultra's fixed 15.0 s input window at 16 kHz.
  public static let maxChunkSamples = 240_000
  /// Silero VAD unified 256 ms step at 16 kHz.
  public static let sileroFrameSamples = 4_096
  /// Trailing audio context prepended to each Silero VAD step.
  public static let sileroContextSamples = 64
  /// Total Silero VAD input vector length (`64 + 4096`).
  public static let sileroInputSamples = sileroContextSamples + sileroFrameSamples
}

/// Errors produced by dictation model validation, CoreML execution, or session lifecycle.
public enum DictationPipelineError: Error, LocalizedError, Equatable, Sendable {
  case unsupportedOS(minimumVersion: String)
  case missingModelFiles([String])
  case modelLoadFailed(model: String, detail: String)
  case inferenceFailed(stage: String, detail: String)
  case sessionNotActive
  case cancelled

  public var errorDescription: String? {
    switch self {
    case .unsupportedOS(let minimumVersion):
      return "Parakeet Ultra INT8 CoreML models require \(minimumVersion) or later."
    case .missingModelFiles(let files):
      return "Missing voice model files: \(files.joined(separator: ", "))"
    case .modelLoadFailed(let model, let detail):
      return "Failed to load voice model \(model): \(detail)"
    case .inferenceFailed(let stage, let detail):
      return "Voice inference failed at \(stage): \(detail)"
    case .sessionNotActive:
      return "No active voice dictation session."
    case .cancelled:
      return "Voice dictation session was cancelled."
    }
  }
}

/// Configuration for `DictationPipeline` and its default local providers.
public struct DictationPipelineConfig: Equatable, Sendable {
  public static let defaultModelDir = "~/Library/Application Support/FluidAudio/Models"
  public static let defaultEnhanceTimeoutMs = 5_000
  public static let defaultVADThreshold: Float = 0.5

  public var modelDir: String
  public var enhance: Bool
  public var enhanceTimeoutMs: Int
  public var vocabulary: [String]
  public var replacements: [String: String]
  public var vadThreshold: Float

  public init(
    modelDir: String = Self.defaultModelDir,
    enhance: Bool = true,
    enhanceTimeoutMs: Int = Self.defaultEnhanceTimeoutMs,
    vocabulary: [String] = [],
    replacements: [String: String] = [:],
    vadThreshold: Float = Self.defaultVADThreshold
  ) {
    self.modelDir = modelDir
    self.enhance = enhance
    self.enhanceTimeoutMs = enhanceTimeoutMs
    self.vocabulary = vocabulary
    self.replacements = replacements
    self.vadThreshold = vadThreshold
  }
}

/// Resolved filesystem layout and validation diagnostics for local voice models.
public struct VoiceModelPaths: Equatable, Sendable {
  public struct ValidationReport: Equatable, Sendable {
    public let rootDirectory: URL
    public let missingRequiredFiles: [String]
    public let missingOptionalFiles: [String]

    public var parakeetReady: Bool { missingRequiredFiles.isEmpty }
    public var sileroVADReady: Bool { missingOptionalFiles.isEmpty }
    public var allModelsReady: Bool { missingRequiredFiles.isEmpty && missingOptionalFiles.isEmpty }
    public var missingFiles: [String] { missingRequiredFiles + missingOptionalFiles }

    public init(
      rootDirectory: URL,
      missingRequiredFiles: [String],
      missingOptionalFiles: [String]
    ) {
      self.rootDirectory = rootDirectory
      self.missingRequiredFiles = missingRequiredFiles
      self.missingOptionalFiles = missingOptionalFiles
    }
  }

  public let rootURL: URL
  public let parakeetDirectory: URL
  public let preprocessorURL: URL
  public let encoderURL: URL
  public let decoderURL: URL
  public let jointURL: URL
  public let vocabURL: URL
  public let sileroVADURL: URL

  public init(modelDir: String = DictationPipelineConfig.defaultModelDir) {
    let expanded = (modelDir as NSString).expandingTildeInPath
    let root = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
    self.rootURL = root
    let parakeet = root.appendingPathComponent("parakeet-ultra", isDirectory: true)
    self.parakeetDirectory = parakeet
    self.preprocessorURL = parakeet.appendingPathComponent(
      "Preprocessor.mlmodelc", isDirectory: true)
    self.encoderURL = parakeet.appendingPathComponent("Encoder.mlmodelc", isDirectory: true)
    self.decoderURL = parakeet.appendingPathComponent("Decoder.mlmodelc", isDirectory: true)
    self.jointURL = parakeet.appendingPathComponent("JointDecisionv3.mlmodelc", isDirectory: true)
    self.vocabURL = parakeet.appendingPathComponent("parakeet_vocab.json", isDirectory: false)
    self.sileroVADURL =
      root
      .appendingPathComponent("silero-vad", isDirectory: true)
      .appendingPathComponent("silero-vad-unified-256ms-v6.2.1.mlmodelc", isDirectory: true)
  }

  /// Validates the expected `.mlmodelc` bundles and vocabulary file on disk.
  public func validate(fileManager: FileManager = .default) -> ValidationReport {
    let required: [(relative: String, url: URL, expectDirectory: Bool)] = [
      ("parakeet-ultra/Preprocessor.mlmodelc", preprocessorURL, true),
      ("parakeet-ultra/Encoder.mlmodelc", encoderURL, true),
      ("parakeet-ultra/Decoder.mlmodelc", decoderURL, true),
      ("parakeet-ultra/JointDecisionv3.mlmodelc", jointURL, true),
      ("parakeet-ultra/parakeet_vocab.json", vocabURL, false),
    ]
    let optional: [(relative: String, url: URL, expectDirectory: Bool)] = [
      ("silero-vad/silero-vad-unified-256ms-v6.2.1.mlmodelc", sileroVADURL, true)
    ]

    func isPresent(_ url: URL, expectDirectory: Bool) -> Bool {
      var isDir: ObjCBool = false
      guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir) else { return false }
      return isDir.boolValue == expectDirectory
    }

    let missingRequired = required.compactMap { item in
      isPresent(item.url, expectDirectory: item.expectDirectory) ? nil : item.relative
    }
    let missingOptional = optional.compactMap { item in
      isPresent(item.url, expectDirectory: item.expectDirectory) ? nil : item.relative
    }

    return ValidationReport(
      rootDirectory: rootURL,
      missingRequiredFiles: missingRequired,
      missingOptionalFiles: missingOptional)
  }
}

// MARK: - Pipeline Result & Health Types

/// Transcription result for one sealed audio chunk.
public struct VoiceChunkResult: Equatable, Sendable {
  public let chunkIndex: Int
  public let text: String
  public let tokenCount: Int
  public let audioDurationMs: Double
  public let inferenceDurationMs: Double
  public let hasOverlapPrefix: Bool

  public init(
    chunkIndex: Int,
    text: String,
    tokenCount: Int = 0,
    audioDurationMs: Double,
    inferenceDurationMs: Double,
    hasOverlapPrefix: Bool = false
  ) {
    self.chunkIndex = chunkIndex
    self.text = text
    self.tokenCount = tokenCount
    self.audioDurationMs = audioDurationMs
    self.inferenceDurationMs = inferenceDurationMs
    self.hasOverlapPrefix = hasOverlapPrefix
  }
}

/// End-to-end latency breakdown for a completed dictation session.
public struct VoiceTranscriptionTimings: Equatable, Sendable {
  public let audioDurationMs: Double
  public let totalASRMs: Double
  public let tailFlushASRMs: Double
  public let enhanceMs: Double
  public let totalFinishMs: Double

  public init(
    audioDurationMs: Double,
    totalASRMs: Double,
    tailFlushASRMs: Double,
    enhanceMs: Double,
    totalFinishMs: Double
  ) {
    self.audioDurationMs = audioDurationMs
    self.totalASRMs = totalASRMs
    self.tailFlushASRMs = tailFlushASRMs
    self.enhanceMs = enhanceMs
    self.totalFinishMs = totalFinishMs
  }
}

/// Final dictation output combining stitched STT text, normalized raw text, and optional LLM polish.
public struct VoiceTranscriptionResult: Equatable, Sendable {
  public let rawText: String
  public let finalText: String
  public let enhanced: Bool
  public let enhancementFallbackReason: String?
  public let chunks: [VoiceChunkResult]
  public let timings: VoiceTranscriptionTimings

  public init(
    rawText: String,
    finalText: String,
    enhanced: Bool,
    enhancementFallbackReason: String? = nil,
    chunks: [VoiceChunkResult],
    timings: VoiceTranscriptionTimings
  ) {
    self.rawText = rawText
    self.finalText = finalText
    self.enhanced = enhanced
    self.enhancementFallbackReason = enhancementFallbackReason
    self.chunks = chunks
    self.timings = timings
  }
}

/// Structured dictation subsystem health report for diagnostics (`flash resident doctor`).
public struct VoiceHealthReport: Equatable, Sendable {
  public let models: VoiceModelPaths.ValidationReport
  public let asrSupportedOnOS: Bool
  public let vad: ProviderHealth?
  public let stt: ProviderHealth
  public let llm: ProviderHealth?
  public let llmStatus: LLMServiceStatus?

  public var isReady: Bool { asrSupportedOnOS && models.parakeetReady }

  public var isFullyReady: Bool {
    guard asrSupportedOnOS, models.allModelsReady else { return false }
    guard let llm else { return true }
    return llm.available
  }

  public init(
    models: VoiceModelPaths.ValidationReport,
    asrSupportedOnOS: Bool,
    vad: ProviderHealth? = nil,
    stt: ProviderHealth,
    llm: ProviderHealth? = nil,
    llmStatus: LLMServiceStatus? = nil
  ) {
    self.models = models
    self.asrSupportedOnOS = asrSupportedOnOS
    self.vad = vad
    self.stt = stt
    self.llm = llm
    self.llmStatus = llmStatus
  }
}

// MARK: - DSP Helpers

/// Vectorized audio level and normalization primitives built on Accelerate (`vDSP`).
public enum VoiceAudioDSP {
  /// Root-mean-square amplitude of a 16 kHz mono PCM buffer.
  public static func rms(_ samples: [Float]) -> Float {
    guard !samples.isEmpty else { return 0 }
    var value: Float = 0
    vDSP_rmsqv(samples, 1, &value, vDSP_Length(samples.count))
    return value.isFinite ? max(value, 0) : 0
  }

  /// Peak absolute amplitude of a PCM buffer.
  public static func peak(_ samples: [Float]) -> Float {
    guard !samples.isEmpty else { return 0 }
    var value: Float = 0
    vDSP_maxmgv(samples, 1, &value, vDSP_Length(samples.count))
    return value.isFinite ? max(value, 0) : 0
  }

  /// Maps buffer RMS into a perceptually smooth `[0, 1]` meter level using a dBFS scale.
  public static func normalizedLevel(
    _ samples: [Float],
    floorDB: Float = -50,
    ceilingDB: Float = -6
  ) -> Float {
    let value = rms(samples)
    guard value > 1e-7, ceilingDB > floorDB else { return 0 }
    let db = 20 * log10f(value)
    let normalized = (db - floorDB) / (ceilingDB - floorDB)
    return min(max(normalized, 0), 1)
  }

  /// Energy-RMS speech probability `[0, 1]` used when no neural VAD provider is available.
  public static func energySpeechProbability(
    _ samples: [Float],
    thresholdRMS: Float = 0.015
  ) -> Float {
    let threshold = max(thresholdRMS, 1e-4)
    let value = rms(samples)
    guard value > 0 else { return 0 }
    if value >= threshold {
      let excess = (value - threshold) / (threshold * 2)
      return min(0.5 + excess * 0.5, 1.0)
    }
    return max((value / threshold) * 0.5, 0)
  }

  /// Scales a quiet buffer up toward `targetPeak` without exceeding `maxGain`.
  public static func peakNormalize(
    _ samples: [Float],
    targetPeak: Float = 0.95,
    maxGain: Float = 10.0
  ) -> [Float] {
    guard !samples.isEmpty else { return [] }
    let currentPeak = peak(samples)
    guard currentPeak > 1e-6 else { return samples }
    var gain = min(targetPeak / currentPeak, maxGain)
    guard gain != 1.0 else { return samples }
    var output = [Float](repeating: 0, count: samples.count)
    vDSP_vsmul(samples, 1, &gain, &output, 1, vDSP_Length(samples.count))
    return output
  }

  /// Frame-level acoustic snapshot from a 16 kHz mono PCM buffer: broadband
  /// RMS/peak plus seven Mel-spaced Parseval-normalized speech band amplitudes
  /// spanning `110 Hz` – `6.4 kHz`.
  public struct SpeechFrameMetrics: Equatable, Sendable {
    public static let bandCount = 7

    public let rms: Float
    public let peak: Float
    public let bandAmplitudes: [Float]

    public init(rms: Float, peak: Float, bandAmplitudes: [Float]) {
      self.rms = rms.isFinite ? max(rms, 0) : 0
      self.peak = peak.isFinite ? max(peak, 0) : 0
      if bandAmplitudes.count == Self.bandCount {
        self.bandAmplitudes = bandAmplitudes.map { $0.isFinite ? max($0, 0) : 0 }
      } else {
        var padded = [Float](repeating: 0, count: Self.bandCount)
        for index in 0..<min(Self.bandCount, bandAmplitudes.count) {
          let value = bandAmplitudes[index]
          padded[index] = value.isFinite ? max(value, 0) : 0
        }
        self.bandAmplitudes = padded
      }
    }

    public static let silent = SpeechFrameMetrics(
      rms: 0,
      peak: 0,
      bandAmplitudes: Array(repeating: 0, count: bandCount))
  }

  /// Cached Hann-windowed 512-point Type-II DCT bank (`15.625 Hz/bin` at 16 kHz)
  /// producing seven perceptually spaced speech bands with zero unsafe pointers.
  private final class SpeechBandAnalyzer: @unchecked Sendable {
    static let shared = SpeechBandAnalyzer()
    static let frameSize = 512
    /// Seven Mel/logarithmically spaced voice bands (`110 Hz` – `6.4 kHz`):
    /// F0 warmth, upper F0, vowel F1 body, F1/F2 clarity, F2 articulation,
    /// F3 presence, and high consonant sibilance.
    static let bandRanges: [Range<Int>] = [
      7..<16,  // 109 – 250 Hz
      16..<29,  // 250 – 453 Hz
      29..<51,  // 453 – 797 Hz
      51..<86,  // 797 – 1344 Hz
      86..<141,  // 1344 – 2203 Hz
      141..<230,  // 2203 – 3594 Hz
      230..<410,  // 3594 – 6406 Hz
    ]

    private let lock = NSLock()
    private let dct: vDSP.DCT?
    private let window: [Float]
    /// Parseval scale restoring time-domain RMS for Hann-windowed Accelerate DCT-II
    /// (`sqrt(2 / (3/8)) / N`), verified invariant across all seven voice bands.
    private let parsevalScale: Float

    private init() {
      self.dct = vDSP.DCT(count: Self.frameSize, transformType: .II)
      self.window = vDSP.window(
        ofType: Float.self,
        usingSequence: .hanningDenormalized,
        count: Self.frameSize,
        isHalfWindow: false)
      self.parsevalScale = sqrtf(2.0 / 0.375) / Float(Self.frameSize)
    }

    func bandAmplitudes(for samples: [Float]) -> [Float] {
      guard !samples.isEmpty, let dct else {
        return Array(repeating: 0, count: SpeechFrameMetrics.bandCount)
      }
      var peakBands = [Float](repeating: 0, count: SpeechFrameMetrics.bandCount)
      let frameSize = Self.frameSize

      lock.lock()
      defer { lock.unlock() }

      if samples.count >= frameSize {
        // Analyze up to two non-overlapping 512-sample (32 ms) subframes from
        // the trailing edge and retain per-band peaks so crisp consonants are
        // never smeared across a 64 ms CoreAudio buffer.
        let subframeCount = min(2, samples.count / frameSize)
        let startBase = samples.count - subframeCount * frameSize
        for subframe in 0..<subframeCount {
          let offset = startBase + subframe * frameSize
          let slice = Array(samples[offset..<(offset + frameSize)])
          accumulateBands(slice, dct: dct, energyCompensation: 1.0, into: &peakBands)
        }
      } else {
        var padded = [Float](repeating: 0, count: frameSize)
        for index in samples.indices {
          padded[index] = samples[index]
        }
        let compensation = sqrtf(Float(frameSize) / Float(samples.count))
        accumulateBands(padded, dct: dct, energyCompensation: compensation, into: &peakBands)
      }
      return peakBands
    }

    private func accumulateBands(
      _ frame: [Float],
      dct: vDSP.DCT,
      energyCompensation: Float,
      into peakBands: inout [Float]
    ) {
      let windowed = vDSP.multiply(frame, window)
      let coeffs = dct.transform(windowed)
      let scale = parsevalScale * energyCompensation
      for (index, range) in Self.bandRanges.enumerated() {
        var sumSq: Float = 0
        for bin in range {
          let value = coeffs[bin]
          sumSq += value * value
        }
        let bandRMS = sqrtf(sumSq) * scale
        if bandRMS.isFinite, bandRMS > peakBands[index] {
          peakBands[index] = bandRMS
        }
      }
    }
  }

  /// Computes broadband RMS, peak, and seven Mel-spaced speech band amplitudes
  /// from a 16 kHz mono PCM frame for perceptual meter visualization.
  public static func speechFrameMetrics(_ samples: [Float]) -> SpeechFrameMetrics {
    guard !samples.isEmpty else { return .silent }
    let frameRMS = rms(samples)
    let framePeak = peak(samples)
    guard framePeak > 1e-7 else { return .silent }
    let bands = SpeechBandAnalyzer.shared.bandAmplitudes(for: samples)
    return SpeechFrameMetrics(rms: frameRMS, peak: framePeak, bandAmplitudes: bands)
  }
}

// MARK: - Pure Text Normalization & Overlap Stitching

/// Pure SentencePiece detokenization, chunk overlap stitching, and NFC Unicode-aware
/// replacement/vocabulary normalization for bilingual EN/FR dictation.
public enum VoiceTextNormalizer {
  /// Common French elision prefixes that bind tightly to an apostrophe (`l'école`, `d'accord`).
  private static let frenchElisionPrefixes: Set<String> = [
    "c", "d", "j", "l", "m", "n", "s", "t",
    "qu", "jusqu", "lorsqu", "puisqu", "quoiqu", "presqu", "quelqu", "aujourd",
  ]

  /// Returns true for Parakeet/SentencePiece control tokens (`<unk>`, `<pad>`, `<|fr|>`, etc.).
  public static func isSpecialToken(_ token: String) -> Bool {
    token.count >= 2 && token.first == "<" && token.last == ">"
  }

  /// Detokenizes SentencePiece (`▁`) or Parakeet v3 (` `) token pieces into clean NFC text.
  public static func detokenize(_ pieces: [String]) -> String {
    var raw = ""
    raw.reserveCapacity(pieces.count * 4)
    for piece in pieces {
      guard !piece.isEmpty, !isSpecialToken(piece) else { continue }
      raw.append(piece.replacingOccurrences(of: "\u{2581}", with: " "))
    }
    return normalizeSpacingAndPunctuation(raw)
  }

  /// Detokenizes token IDs against a vocabulary table.
  public static func detokenize(tokenIDs: [Int32], vocab: [Int: String]) -> String {
    let pieces = tokenIDs.compactMap { vocab[Int($0)] }
    return detokenize(pieces)
  }

  /// Normalizes whitespace, punctuation spacing, and French elision apostrophes into NFC text.
  public static func normalizeSpacingAndPunctuation(_ input: String) -> String {
    let nfc = input.precomposedStringWithCanonicalMapping
    var collapsed = ""
    collapsed.reserveCapacity(nfc.count)
    var previousWasSpace = true
    for ch in nfc {
      if ch.isWhitespace {
        if !previousWasSpace {
          collapsed.append(" ")
          previousWasSpace = true
        }
      } else {
        collapsed.append(ch)
        previousWasSpace = false
      }
    }
    if collapsed.last == " " {
      collapsed.removeLast()
    }
    guard !collapsed.isEmpty else { return "" }

    let apostropheFixed = fixFrenchElisionApostrophes(collapsed)
    return fixPunctuationSpacing(apostropheFixed).precomposedStringWithCanonicalMapping
  }

  /// Stitches sequential chunk transcripts, deduplicating overlapping word sequences
  /// across soft-limit chunk boundaries (`hasOverlapPrefix == true`).
  public static func stitchChunks(_ chunks: [VoiceChunkResult]) -> String {
    var combined = ""
    for chunk in chunks {
      let piece = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !piece.isEmpty else { continue }
      if combined.isEmpty {
        combined = piece
      } else if chunk.hasOverlapPrefix {
        combined = stitchOverlap(previous: combined, next: piece)
      } else {
        combined = "\(combined) \(piece)"
      }
    }
    return combined.precomposedStringWithCanonicalMapping
  }

  /// Joins `previous` and `next` while removing the longest overlapping suffix/prefix word span.
  public static func stitchOverlap(
    previous: String,
    next: String,
    maxOverlapWords: Int = 12
  ) -> String {
    let prevTrimmed = previous.trimmingCharacters(in: .whitespacesAndNewlines)
    let nextTrimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prevTrimmed.isEmpty else { return nextTrimmed }
    guard !nextTrimmed.isEmpty else { return prevTrimmed }

    var prevWords = prevTrimmed.split(whereSeparator: \.isWhitespace).map(String.init)
    let nextWords = nextTrimmed.split(whereSeparator: \.isWhitespace).map(String.init)
    let prevKeys = prevWords.map(normalizedMatchKey)
    let nextKeys = nextWords.map(normalizedMatchKey)

    let maxWindow = min(maxOverlapWords, prevWords.count, nextWords.count)

    // 1. Exact suffix of `previous` matching prefix of `next`.
    if maxWindow >= 1 {
      for k in stride(from: maxWindow, through: 1, by: -1) {
        let prevStart = prevKeys.count - k
        if keysMatch(prevKeys, startA: prevStart, nextKeys, startB: 0, length: k) {
          let remainder = Array(nextWords[k...])
          if remainder.isEmpty {
            return prevWords.joined(separator: " ")
          }
          // Strip a synthetic chunk-end period/comma on the seam word if `next` didn't end a sentence there.
          if let lastPrev = prevWords.last,
            let seamNext = nextWords[safe: k - 1],
            hasTrailingSeamPunctuation(lastPrev),
            !hasTrailingSeamPunctuation(seamNext)
          {
            prevWords[prevWords.count - 1] = stripTrailingSeamPunctuation(lastPrev)
          }
          return (prevWords + remainder).joined(separator: " ")
        }
      }
    }

    // 2. Cut-off partial word tolerance (1 trailing word in `previous` OR 1 leading word in `next`),
    //    requiring at least 2 consecutive matching words so common articles never cause false trims.
    let tolerantMax = min(maxOverlapWords, prevWords.count - 1, nextWords.count)
    if tolerantMax >= 2 {
      for k in stride(from: tolerantMax, through: 2, by: -1) {
        let prevStart = prevKeys.count - 1 - k
        if keysMatch(prevKeys, startA: prevStart, nextKeys, startB: 0, length: k) {
          let prefix = Array(prevWords[..<prevStart])
          return (prefix + nextWords).joined(separator: " ")
        }
      }
    }

    let leadingTrimMax = min(maxOverlapWords, prevWords.count, nextWords.count - 1)
    if leadingTrimMax >= 2 {
      for k in stride(from: leadingTrimMax, through: 2, by: -1) {
        let prevStart = prevKeys.count - k
        if keysMatch(prevKeys, startA: prevStart, nextKeys, startB: 1, length: k) {
          let remainder = Array(nextWords[(1 + k)...])
          return (prevWords + remainder).joined(separator: " ")
        }
      }
    }

    return "\(prevTrimmed) \(nextTrimmed)"
  }

  /// Applies explicit `replacements` and `vocabulary` casing fixes using NFC Unicode word boundaries.
  /// Never splits mid-word across accented Latin letters (`é`, `è`, `ê`, `à`, `ç`, `œ`, etc.).
  public static func applyReplacementsAndVocabulary(
    _ text: String,
    replacements: [String: String],
    vocabulary: [String]
  ) -> String {
    var current = text.precomposedStringWithCanonicalMapping
    guard !current.isEmpty else { return current }

    if !replacements.isEmpty {
      let rules =
        replacements
        .map {
          (
            key: $0.key.precomposedStringWithCanonicalMapping,
            value: $0.value.precomposedStringWithCanonicalMapping
          )
        }
        .filter { !$0.key.isEmpty }
        .sorted { lhs, rhs in
          if lhs.key.count != rhs.key.count { return lhs.key.count > rhs.key.count }
          return lhs.key < rhs.key
        }
      current = applyWordBoundaryRules(to: current, rules: rules)
    }

    if !vocabulary.isEmpty {
      var seen: Set<String> = []
      let vocabRules: [(key: String, value: String)] =
        vocabulary
        .map {
          $0.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        }
        .filter { !$0.isEmpty }
        .sorted { lhs, rhs in
          if lhs.count != rhs.count { return lhs.count > rhs.count }
          return lhs < rhs
        }
        .compactMap { term in
          let folded = term.lowercased()
          guard seen.insert(folded).inserted else { return nil }
          return (key: term, value: term)
        }
      current = applyWordBoundaryRules(to: current, rules: vocabRules)
    }

    return current.precomposedStringWithCanonicalMapping
  }

  // MARK: - Private Normalization Helpers

  private static func isWordCharacter(_ character: Character) -> Bool {
    for scalar in character.unicodeScalars {
      if scalar.properties.isAlphabetic || scalar.properties.numericType != nil || scalar == "_" {
        return true
      }
    }
    return false
  }

  private static func isApostrophe(_ character: Character) -> Bool {
    character == "'" || character == "\u{2019}"
  }

  private static func fixFrenchElisionApostrophes(_ text: String) -> String {
    let chars = Array(text)
    var output: [Character] = []
    output.reserveCapacity(chars.count)

    var index = 0
    while index < chars.count {
      let ch = chars[index]

      // Pattern 1: `<elision> '<letter>` -> `<elision>'<letter>` (remove space before apostrophe).
      if ch == " ",
        index + 2 < chars.count,
        isApostrophe(chars[index + 1]),
        isWordCharacter(chars[index + 2]),
        trailingWordIsFrenchElision(in: output)
      {
        index += 1
        continue
      }

      output.append(ch)

      // Pattern 2: `<elision>' <letter>` -> `<elision>'<letter>` (remove space after apostrophe).
      if isApostrophe(ch),
        index + 2 < chars.count,
        chars[index + 1] == " ",
        isWordCharacter(chars[index + 2]),
        trailingWordBeforeApostropheIsFrenchElision(in: output)
      {
        index += 2
        continue
      }

      index += 1
    }

    return String(output)
  }

  private static func trailingWordIsFrenchElision(in chars: [Character]) -> Bool {
    guard !chars.isEmpty else { return false }
    var start = chars.count
    while start > 0, isWordCharacter(chars[start - 1]) {
      start -= 1
    }
    guard start < chars.count else { return false }
    let word = String(chars[start...]).lowercased()
    return frenchElisionPrefixes.contains(word)
  }

  private static func trailingWordBeforeApostropheIsFrenchElision(in chars: [Character]) -> Bool {
    guard chars.count >= 2 else { return false }
    return trailingWordIsFrenchElision(in: Array(chars.dropLast()))
  }

  private static func fixPunctuationSpacing(_ text: String) -> String {
    let noSpaceBefore: Set<Character> = [",", ".", "!", "?", ";", ":", ")", "]"]
    let noSpaceAfter: Set<Character> = ["(", "["]

    let chars = Array(text)
    var output: [Character] = []
    output.reserveCapacity(chars.count)

    for ch in chars {
      if noSpaceBefore.contains(ch), output.last == " " {
        output.removeLast()
      }
      if ch == " ", let prev = output.last, noSpaceAfter.contains(prev) {
        continue
      }
      output.append(ch)
    }
    return String(output)
  }

  private static func normalizedMatchKey(_ word: String) -> String {
    let nfc = word.precomposedStringWithCanonicalMapping.lowercased()
    let trimmed = nfc.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    return trimmed.isEmpty ? nfc : trimmed
  }

  private static func keysMatch(
    _ a: [String],
    startA: Int,
    _ b: [String],
    startB: Int,
    length: Int
  ) -> Bool {
    guard length > 0, startA >= 0, startB >= 0,
      startA + length <= a.count, startB + length <= b.count
    else { return false }
    for offset in 0..<length {
      if a[startA + offset] != b[startB + offset] { return false }
    }
    return true
  }

  private static func hasTrailingSeamPunctuation(_ word: String) -> Bool {
    guard let last = word.last else { return false }
    return last == "." || last == ","
  }

  private static func stripTrailingSeamPunctuation(_ word: String) -> String {
    guard hasTrailingSeamPunctuation(word) else { return word }
    return String(word.dropLast())
  }

  /// Single-pass left-to-right replacement respecting NFC Unicode word boundaries.
  /// Rules must already be sorted longest-key-first.
  private static func applyWordBoundaryRules(
    to text: String,
    rules: [(key: String, value: String)]
  ) -> String {
    guard !rules.isEmpty else { return text }

    let prepared: [(chars: [Character], startsWithWord: Bool, endsWithWord: Bool, value: String)] =
      rules.map { rule in
        let lowerChars = Array(rule.key.lowercased())
        return (
          chars: lowerChars,
          startsWithWord: lowerChars.first.map(isWordCharacter) ?? false,
          endsWithWord: lowerChars.last.map(isWordCharacter) ?? false,
          value: rule.value
        )
      }

    let original = Array(text)
    let lowered = original.map { Character(String($0).lowercased()) }

    var result = ""
    result.reserveCapacity(text.count)

    var index = 0
    while index < original.count {
      var matched = false
      for rule in prepared {
        let len = rule.chars.count
        guard index + len <= lowered.count else { continue }

        if rule.startsWithWord, index > 0, isWordCharacter(original[index - 1]) {
          continue
        }
        if rule.endsWithWord, index + len < original.count, isWordCharacter(original[index + len]) {
          continue
        }

        var equals = true
        for offset in 0..<len {
          if lowered[index + offset] != rule.chars[offset] {
            equals = false
            break
          }
        }
        if equals {
          result.append(rule.value)
          index += len
          matched = true
          break
        }
      }

      if !matched {
        result.append(original[index])
        index += 1
      }
    }

    return result
  }
}

// MARK: - Streaming VAD Chunking State Machine

/// Explicit state machine turning 16 kHz PCM frames + VAD probabilities into bounded chunks:
/// - Trims leading silence (preserving a short onset pre-roll) and skips pure-silence sessions.
/// - Splits on natural `>= 400 ms` silence pauses once `>= 4.0 s` of speech is accumulated.
/// - Soft-splits continuous speech at `13.5 s` with `1.0 s` overlap (staying inside Parakeet's `15.0 s` window).
/// - Flushes the final tail cleanly with trailing silence trimmed.
public struct VoiceAudioChunker: Sendable {
  public struct Configuration: Equatable, Sendable {
    public var sampleRate: Int
    public var speechThreshold: Float
    public var preRollSamples: Int
    public var postSpeechPaddingSamples: Int
    public var pauseSplitSilenceSamples: Int
    public var minSpeechForPauseSplitSamples: Int
    public var softLimitSamples: Int
    public var overlapSamples: Int
    public var maxChunkSamples: Int

    public init(
      sampleRate: Int = VoiceAudioFormat.sampleRate,
      speechThreshold: Float = DictationPipelineConfig.defaultVADThreshold,
      preRollSamples: Int = VoiceAudioFormat.sileroFrameSamples,
      postSpeechPaddingSamples: Int = 2_400,
      pauseSplitSilenceSamples: Int = 6_400,
      minSpeechForPauseSplitSamples: Int = 64_000,
      softLimitSamples: Int = 216_000,
      overlapSamples: Int = 16_000,
      maxChunkSamples: Int = VoiceAudioFormat.maxChunkSamples
    ) {
      self.sampleRate = max(sampleRate, 1)
      self.speechThreshold = speechThreshold
      self.preRollSamples = max(preRollSamples, 0)
      self.postSpeechPaddingSamples = max(postSpeechPaddingSamples, 0)
      self.pauseSplitSilenceSamples = max(pauseSplitSilenceSamples, 1)
      self.minSpeechForPauseSplitSamples = max(minSpeechForPauseSplitSamples, 1)
      self.softLimitSamples = min(max(softLimitSamples, 1), max(maxChunkSamples, 1))
      self.overlapSamples = min(max(overlapSamples, 0), max(self.softLimitSamples - 1, 0))
      self.maxChunkSamples = max(maxChunkSamples, self.softLimitSamples)
    }
  }

  public struct SealedChunk: Equatable, Sendable {
    public let index: Int
    public let samples: [Float]
    public let hasOverlapPrefix: Bool

    public init(index: Int, samples: [Float], hasOverlapPrefix: Bool) {
      self.index = index
      self.samples = samples
      self.hasOverlapPrefix = hasOverlapPrefix
    }
  }

  public enum State: Equatable, Sendable {
    case awaitingSpeech
    case speaking
  }

  public let config: Configuration
  public private(set) var state: State = .awaitingSpeech

  private var preRollBuffer: [Float] = []
  private var activeBuffer: [Float] = []
  private var activeSpeechSamples = 0
  private var trailingSilenceSamples = 0
  private var nextChunkIndex = 0
  private var nextChunkHasOverlapPrefix = false
  private var hasNewSpeechSinceSplit = false

  public init(config: Configuration = Configuration()) {
    self.config = config
  }

  public mutating func reset() {
    state = .awaitingSpeech
    preRollBuffer.removeAll(keepingCapacity: true)
    activeBuffer.removeAll(keepingCapacity: true)
    activeSpeechSamples = 0
    trailingSilenceSamples = 0
    nextChunkIndex = 0
    nextChunkHasOverlapPrefix = false
    hasNewSpeechSinceSplit = false
  }

  /// Feeds a PCM frame and its speech probability (`0...1`), returning any sealed chunks.
  public mutating func append(samples: [Float], speechProbability: Float) -> [SealedChunk] {
    guard !samples.isEmpty else { return [] }
    let isSpeech = speechProbability >= config.speechThreshold
    var sealed: [SealedChunk] = []

    switch state {
    case .awaitingSpeech:
      if isSpeech {
        state = .speaking
        activeBuffer.removeAll(keepingCapacity: true)
        if !preRollBuffer.isEmpty {
          activeBuffer.append(contentsOf: preRollBuffer)
          preRollBuffer.removeAll(keepingCapacity: true)
        }
        activeBuffer.append(contentsOf: samples)
        activeSpeechSamples = samples.count
        trailingSilenceSamples = 0
        hasNewSpeechSinceSplit = true
      } else {
        appendPreRoll(samples)
        return []
      }

    case .speaking:
      activeBuffer.append(contentsOf: samples)
      if isSpeech {
        activeSpeechSamples += samples.count
        trailingSilenceSamples = 0
        hasNewSpeechSinceSplit = true
      } else {
        trailingSilenceSamples += samples.count
      }
    }

    // 1. Soft-limit splitting (`13.5 s` with `1.0 s` overlap) keeps every chunk inside `15.0 s`.
    while activeBuffer.count >= config.softLimitSamples {
      let cut = config.softLimitSamples
      let chunkSamples = Array(activeBuffer[..<cut])
      sealed.append(
        SealedChunk(
          index: nextChunkIndex,
          samples: chunkSamples,
          hasOverlapPrefix: nextChunkHasOverlapPrefix))
      nextChunkIndex += 1

      let overlapStart = max(0, cut - config.overlapSamples)
      let carriedExcess = activeBuffer.count - cut
      activeBuffer = Array(activeBuffer[overlapStart...])
      nextChunkHasOverlapPrefix = config.overlapSamples > 0
      hasNewSpeechSinceSplit = carriedExcess > 0 && trailingSilenceSamples < carriedExcess
      trailingSilenceSamples = min(trailingSilenceSamples, activeBuffer.count)
      activeSpeechSamples = max(0, activeBuffer.count - trailingSilenceSamples)
    }

    // 2. Natural silence pause split (`>= 400 ms` silence after `>= 4.0 s` speech).
    if state == .speaking,
      trailingSilenceSamples >= config.pauseSplitSilenceSamples
    {
      if !hasNewSpeechSinceSplit {
        // Only carried overlap plus silence remained; drop back cleanly to awaiting speech.
        let tailSilence = Array(activeBuffer.suffix(config.preRollSamples))
        activeBuffer.removeAll(keepingCapacity: true)
        preRollBuffer = tailSilence
        activeSpeechSamples = 0
        trailingSilenceSamples = 0
        nextChunkHasOverlapPrefix = false
        state = .awaitingSpeech
      } else if activeSpeechSamples >= config.minSpeechForPauseSplitSamples {
        let trimmed = trimTrailingSilence(
          from: activeBuffer, trailingSilence: trailingSilenceSamples)
        let tailSilence = Array(activeBuffer.suffix(config.preRollSamples))
        if !trimmed.isEmpty {
          sealed.append(
            SealedChunk(
              index: nextChunkIndex,
              samples: trimmed,
              hasOverlapPrefix: nextChunkHasOverlapPrefix))
          nextChunkIndex += 1
        }
        activeBuffer.removeAll(keepingCapacity: true)
        preRollBuffer = tailSilence
        activeSpeechSamples = 0
        trailingSilenceSamples = 0
        nextChunkHasOverlapPrefix = false
        hasNewSpeechSinceSplit = false
        state = .awaitingSpeech
      }
    }

    return sealed
  }

  /// Flushes any remaining spoken tail at end-of-recording with trailing silence trimmed.
  public mutating func flush() -> [SealedChunk] {
    defer { reset() }
    guard state == .speaking, hasNewSpeechSinceSplit, activeSpeechSamples > 0 else {
      return []
    }
    let trimmed = trimTrailingSilence(from: activeBuffer, trailingSilence: trailingSilenceSamples)
    guard !trimmed.isEmpty else { return [] }

    // Safety cap: if a caller configured `softLimitSamples == maxChunkSamples`, stay bounded.
    let bounded =
      trimmed.count > config.maxChunkSamples
      ? Array(trimmed.prefix(config.maxChunkSamples))
      : trimmed

    let chunk = SealedChunk(
      index: nextChunkIndex,
      samples: bounded,
      hasOverlapPrefix: nextChunkHasOverlapPrefix)
    nextChunkIndex += 1
    return [chunk]
  }

  private mutating func appendPreRoll(_ samples: [Float]) {
    guard config.preRollSamples > 0 else { return }
    if samples.count >= config.preRollSamples {
      preRollBuffer = Array(samples.suffix(config.preRollSamples))
    } else {
      preRollBuffer.append(contentsOf: samples)
      if preRollBuffer.count > config.preRollSamples {
        preRollBuffer.removeFirst(preRollBuffer.count - config.preRollSamples)
      }
    }
  }

  private func trimTrailingSilence(from buffer: [Float], trailingSilence: Int) -> [Float] {
    guard trailingSilence > config.postSpeechPaddingSamples else { return buffer }
    let dropCount = min(trailingSilence - config.postSpeechPaddingSamples, buffer.count)
    return Array(buffer.dropLast(dropCount))
  }
}

// MARK: - DictationPipeline Orchestrator

/// Composable dictation pipeline orchestrating optional `VADProvider`, streaming
/// chunked `STTProvider`, NFC normalization/overlap stitching, and optional
/// post-transcription cleanup via a `DictationPostProcessor` (plugin-backed
/// `dictation.postprocess.v1` -> `llm.v1` in production).
public final class DictationPipeline: Sendable {
  public let config: DictationPipelineConfig
  public let paths: VoiceModelPaths

  private let vad: (any VADProvider)?
  private let stt: any STTProvider
  private let postProcessor: (any DictationPostProcessor)?
  private let chunkerConfig: VoiceAudioChunker.Configuration
  private let sessionLock = OSAllocatedUnfairLock<ActiveSession?>(initialState: nil)

  private struct QueuedChunk: Sendable {
    let chunk: VoiceAudioChunker.SealedChunk
    let isTail: Bool
  }

  private struct SessionWorkerOutput: Sendable {
    let chunks: [VoiceChunkResult]
    let totalAudioSamples: Int
    let tailFlushASRMs: Double
  }

  private struct ActiveSession: Sendable {
    let id: UUID
    let audioContinuation: AsyncStream<[Float]>.Continuation
    let workerTask: Task<SessionWorkerOutput, Error>
    let prewarmLLMTask: Task<Void, Never>?
  }

  public init(
    config: DictationPipelineConfig = DictationPipelineConfig(),
    postProcessor: (any DictationPostProcessor)? = nil,
    chunkerConfig: VoiceAudioChunker.Configuration? = nil
  ) {
    let resolvedPaths = VoiceModelPaths(modelDir: config.modelDir)
    self.config = config
    self.paths = resolvedPaths
    self.vad = SileroVAD(paths: resolvedPaths)
    self.stt = ParakeetUltraSTT(paths: resolvedPaths)
    self.postProcessor = postProcessor
    self.chunkerConfig =
      chunkerConfig
      ?? VoiceAudioChunker.Configuration(speechThreshold: config.vadThreshold)
  }

  /// Dependency-injected initializer composing any `(any VADProvider)?`,
  /// `any STTProvider`, and `(any DictationPostProcessor)?`.
  public init(
    config: DictationPipelineConfig = DictationPipelineConfig(),
    vad: (any VADProvider)? = nil,
    stt: any STTProvider,
    postProcessor: (any DictationPostProcessor)? = nil,
    chunkerConfig: VoiceAudioChunker.Configuration? = nil
  ) {
    self.config = config
    self.paths = VoiceModelPaths(modelDir: config.modelDir)
    self.vad = vad
    self.stt = stt
    self.postProcessor = postProcessor
    self.chunkerConfig =
      chunkerConfig
      ?? VoiceAudioChunker.Configuration(speechThreshold: config.vadThreshold)
  }

  /// True while a dictation session is active between `beginSession()` and `finishSession()`/`cancelSession()`.
  public var isSessionActive: Bool {
    sessionLock.withLock { $0 != nil }
  }

  /// Warms VAD (when configured) and STT models off-main once on app launch/wake.
  public func prewarm() async throws {
    if let vad {
      async let vadWarm: Void = vad.prewarm()
      async let sttWarm: Void = stt.prewarm()
      _ = try await (vadWarm, sttWarm)
    } else {
      try await stt.prewarm()
    }
  }

  /// Starts a new streaming dictation session: resets VAD/chunker, fires speculative LLM GPU warmup,
  /// and spawns the background VAD + chunk-transcription pipeline.
  public func beginSession() {
    let (audioStream, audioContinuation) = makeAsyncStream(of: [Float].self)

    let prewarmTask: Task<Void, Never>?
    if config.enhance, let postProcessorRef = postProcessor {
      prewarmTask = Task(priority: .utility) {
        await postProcessorRef.prewarm()
      }
    } else {
      prewarmTask = nil
    }

    let vadRef = vad
    let sttRef = stt
    let localChunkerConfig = chunkerConfig

    let workerTask = Task<SessionWorkerOutput, Error>(priority: .userInitiated) {
      vadRef?.reset()
      let (chunkStream, chunkContinuation) = makeAsyncStream(of: QueuedChunk.self)

      async let asrStage: (chunks: [VoiceChunkResult], tailASRMs: Double) = {
        var results: [VoiceChunkResult] = []
        var tailMs: Double = 0
        for await item in chunkStream {
          try Task.checkCancellation()
          let sttResult = try await sttRef.transcribe(
            samples: item.chunk.samples,
            sampleRate: VoiceAudioFormat.sampleRate)
          let audioDurationMs =
            Double(item.chunk.samples.count) / Double(VoiceAudioFormat.sampleRate) * 1_000.0
          let chunkResult = VoiceChunkResult(
            chunkIndex: item.chunk.index,
            text: sttResult.text,
            tokenCount: sttResult.tokenCount,
            audioDurationMs: audioDurationMs,
            inferenceDurationMs: sttResult.durationMs,
            hasOverlapPrefix: item.chunk.hasOverlapPrefix)
          results.append(chunkResult)
          if item.isTail {
            tailMs += sttResult.durationMs
          }
        }
        return (results, tailMs)
      }()

      var chunker = VoiceAudioChunker(config: localChunkerConfig)
      var pendingFrame: [Float] = []
      pendingFrame.reserveCapacity(VoiceAudioFormat.sileroFrameSamples * 2)
      var totalAudioSamples = 0
      let step = VoiceAudioFormat.sileroFrameSamples

      func speechProbability(_ frame: [Float]) throws -> Float {
        if let vadRef {
          return try vadRef.speechProbability(for: frame)
        }
        return VoiceAudioDSP.energySpeechProbability(frame)
      }

      do {
        for await incoming in audioStream {
          try Task.checkCancellation()
          guard !incoming.isEmpty else { continue }
          totalAudioSamples += incoming.count
          pendingFrame.append(contentsOf: incoming)

          var offset = 0
          while pendingFrame.count - offset >= step {
            try Task.checkCancellation()
            let frame = Array(pendingFrame[offset..<(offset + step)])
            offset += step
            let probability = try speechProbability(frame)
            let sealed = chunker.append(samples: frame, speechProbability: probability)
            for chunk in sealed {
              chunkContinuation.yield(QueuedChunk(chunk: chunk, isTail: false))
            }
          }
          if offset > 0 {
            pendingFrame.removeFirst(offset)
          }
        }

        try Task.checkCancellation()
        if !pendingFrame.isEmpty {
          let probability = try speechProbability(pendingFrame)
          let sealed = chunker.append(samples: pendingFrame, speechProbability: probability)
          for chunk in sealed {
            chunkContinuation.yield(QueuedChunk(chunk: chunk, isTail: true))
          }
          pendingFrame.removeAll(keepingCapacity: false)
        }

        let tailChunks = chunker.flush()
        for chunk in tailChunks {
          chunkContinuation.yield(QueuedChunk(chunk: chunk, isTail: true))
        }
        chunkContinuation.finish()
      } catch {
        chunkContinuation.finish()
        throw error
      }

      let (chunks, tailMs) = try await asrStage
      return SessionWorkerOutput(
        chunks: chunks,
        totalAudioSamples: totalAudioSamples,
        tailFlushASRMs: tailMs)
    }

    let newSession = ActiveSession(
      id: UUID(),
      audioContinuation: audioContinuation,
      workerTask: workerTask,
      prewarmLLMTask: prewarmTask)

    let previous = sessionLock.withLock { current -> ActiveSession? in
      let old = current
      current = newSession
      return old
    }

    if let previous {
      previous.audioContinuation.finish()
      previous.workerTask.cancel()
      previous.prewarmLLMTask?.cancel()
    }
  }

  /// Feeds a 16 kHz mono PCM buffer into the active session and synchronously returns
  /// its normalized RMS level `[0, 1]` for live meter rendering.
  @discardableResult
  public func appendAudio(_ samples: [Float]) -> Float {
    let level = VoiceAudioDSP.normalizedLevel(samples)
    guard !samples.isEmpty else { return level }
    let continuation = sessionLock.withLock { $0?.audioContinuation }
    continuation?.yield(samples)
    return level
  }

  /// Flushes the remaining audio tail, waits for all background STT chunks, stitches overlaps,
  /// applies NFC replacements/vocabulary, and optionally polishes via the configured `LLMProvider`.
  public func finishSession(
    onEnhancing: (@Sendable () -> Void)? = nil
  ) async throws -> VoiceTranscriptionResult {
    let clock = ContinuousClock()
    let finishStart = clock.now

    let session = sessionLock.withLock { current -> ActiveSession? in
      let existing = current
      current = nil
      return existing
    }

    guard let session else {
      throw DictationPipelineError.sessionNotActive
    }

    session.audioContinuation.finish()

    let workerOutput: SessionWorkerOutput
    do {
      workerOutput = try await session.workerTask.value
    } catch is CancellationError {
      throw DictationPipelineError.cancelled
    }

    let orderedChunks = workerOutput.chunks.sorted { $0.chunkIndex < $1.chunkIndex }
    let stitched = VoiceTextNormalizer.stitchChunks(orderedChunks)
    let rawText = VoiceTextNormalizer.applyReplacementsAndVocabulary(
      stitched,
      replacements: config.replacements,
      vocabulary: config.vocabulary)

    let audioDurationMs =
      Double(workerOutput.totalAudioSamples) / Double(VoiceAudioFormat.sampleRate) * 1_000.0
    let totalASRMs = orderedChunks.reduce(0.0) { $0 + $1.inferenceDurationMs }

    guard !rawText.isEmpty else {
      let totalFinishMs = durationMillis(finishStart.duration(to: clock.now))
      return VoiceTranscriptionResult(
        rawText: "",
        finalText: "",
        enhanced: false,
        enhancementFallbackReason: nil,
        chunks: orderedChunks,
        timings: VoiceTranscriptionTimings(
          audioDurationMs: audioDurationMs,
          totalASRMs: totalASRMs,
          tailFlushASRMs: workerOutput.tailFlushASRMs,
          enhanceMs: 0,
          totalFinishMs: totalFinishMs))
    }

    if config.enhance, let postProcessor {
      onEnhancing?()
      let enhancement = await postProcessor.polish(
        raw: rawText,
        vocabulary: config.vocabulary,
        timeoutMs: config.enhanceTimeoutMs)
      let totalFinishMs = durationMillis(finishStart.duration(to: clock.now))
      return VoiceTranscriptionResult(
        rawText: rawText,
        finalText: enhancement.text,
        enhanced: enhancement.wasEnhanced,
        enhancementFallbackReason: enhancement.fallbackReason,
        chunks: orderedChunks,
        timings: VoiceTranscriptionTimings(
          audioDurationMs: audioDurationMs,
          totalASRMs: totalASRMs,
          tailFlushASRMs: workerOutput.tailFlushASRMs,
          enhanceMs: enhancement.durationMs,
          totalFinishMs: totalFinishMs))
    }

    let totalFinishMs = durationMillis(finishStart.duration(to: clock.now))
    return VoiceTranscriptionResult(
      rawText: rawText,
      finalText: rawText,
      enhanced: false,
      enhancementFallbackReason: nil,
      chunks: orderedChunks,
      timings: VoiceTranscriptionTimings(
        audioDurationMs: audioDurationMs,
        totalASRMs: totalASRMs,
        tailFlushASRMs: workerOutput.tailFlushASRMs,
        enhanceMs: 0,
        totalFinishMs: totalFinishMs))
  }

  /// Immediately cancels the active session and drops pending buffers and background work.
  public func cancelSession() {
    let session = sessionLock.withLock { current -> ActiveSession? in
      let existing = current
      current = nil
      return existing
    }
    guard let session else { return }
    session.audioContinuation.finish()
    session.workerTask.cancel()
    session.prewarmLLMTask?.cancel()
  }

  /// Validates local model files, OS support, and configured capability providers.
  public func healthCheck() async -> VoiceHealthReport {
    let validation = paths.validate()
    let osSupported = ParakeetUltraSTT.isSupportedOnCurrentOS
    let sttHealth = await stt.healthCheck()
    let vadHealth: ProviderHealth? =
      if let vad {
        await vad.healthCheck()
      } else {
        nil
      }

    var llmHealth: ProviderHealth?
    var llmStatus: LLMServiceStatus?
    if config.enhance, let postProcessor {
      if let status = await postProcessor.checkLLMStatus() {
        llmStatus = status
        llmHealth = status.providerHealth()
      }
    }

    return VoiceHealthReport(
      models: validation,
      asrSupportedOnOS: osSupported,
      vad: vadHealth,
      stt: sttHealth,
      llm: llmHealth,
      llmStatus: llmStatus)
  }

  private func durationMillis(_ duration: Duration) -> Double {
    let comps = duration.components
    return Double(comps.seconds) * 1_000.0 + Double(comps.attoseconds) / 1e15
  }
}

private func makeAsyncStream<Element: Sendable>(
  of _: Element.Type
) -> (AsyncStream<Element>, AsyncStream<Element>.Continuation) {
  var continuation: AsyncStream<Element>.Continuation!
  let stream = AsyncStream<Element> { cont in
    continuation = cont
  }
  return (stream, continuation)
}

extension Array {
  fileprivate subscript(safe index: Int) -> Element? {
    indices.contains(index) ? self[index] : nil
  }
}

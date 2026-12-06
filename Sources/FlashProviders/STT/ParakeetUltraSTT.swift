import Accelerate
@preconcurrency import CoreML
import FlashCore
import Foundation

/// Pure Apple CoreML + Accelerate `STTProvider` for `parakeet-tdt-0.6b-v3-coreml`
/// (`parakeet-ultra` INT8).
///
/// Compute placement matches Apple Silicon characteristics:
/// - `Preprocessor.mlmodelc`: `.cpuOnly` (mel spectrogram)
/// - `Encoder.mlmodelc`: `.cpuAndNeuralEngine` with low-precision accumulation (FastConformer on ANE)
/// - `Decoder.mlmodelc`: `.cpuOnly` (tiny LSTM tensors run faster on P-core AMX than ANE IPC)
/// - `JointDecisionv3.mlmodelc`: `.cpuOnly` (per-frame TDT decision loop without ANE IPC overhead)
public actor ParakeetUltraSTT: STTProvider {
  public nonisolated let id = "parakeet_ultra"
  public nonisolated let locality: ExecutionLocality = .local

  public static let blankTokenID: Int32 = 8_192
  public static let vocabSize = 8_192
  public static let encoderHiddenSize = 1_024
  public static let encoderMaxFrames = 188
  public static let decoderLayers = 2
  public static let decoderHiddenSize = 640
  public static let maxSymbolsPerStep = 10
  public static let maxTotalTokens = 512
  public static let maxDurationStep = 4

  /// Parakeet Ultra's INT8 per-channel linear weights require macOS 14.0+ CoreML runtime.
  public static var isSupportedOnCurrentOS: Bool {
    if #available(macOS 14.0, *) {
      return true
    }
    return false
  }

  private struct Models {
    let preprocessor: MLModel
    let encoder: MLModel
    let decoder: MLModel
    let joint: MLModel
  }

  private struct DecodedToken {
    let id: Int32
    let text: String
    let frameIndex: Int
    let probability: Float
  }

  private struct TensorPool {
    let audioSignal: MLMultiArray  // Float32 [1, 240000]
    let audioLength: MLMultiArray  // Int32 [1]
    let decoderTargets: MLMultiArray  // Int32 [1, 1]
    let decoderTargetLength: MLMultiArray  // Int32 [1] (always 1)
    let decoderH: MLMultiArray  // Float32 [2, 1, 640]
    let decoderC: MLMultiArray  // Float32 [2, 1, 640]
    let encoderStep: MLMultiArray  // Float32 [1, 1024, 1]

    static func make() throws -> TensorPool {
      let audioSignal = try MLMultiArray(
        shape: [1, NSNumber(value: VoiceAudioFormat.maxChunkSamples)],
        dataType: .float32)
      let audioLength = try MLMultiArray(shape: [1], dataType: .int32)
      let decoderTargets = try MLMultiArray(shape: [1, 1], dataType: .int32)
      let decoderTargetLength = try MLMultiArray(shape: [1], dataType: .int32)
      let decoderH = try MLMultiArray(
        shape: [
          NSNumber(value: ParakeetUltraSTT.decoderLayers),
          1,
          NSNumber(value: ParakeetUltraSTT.decoderHiddenSize),
        ],
        dataType: .float32)
      let decoderC = try MLMultiArray(
        shape: [
          NSNumber(value: ParakeetUltraSTT.decoderLayers),
          1,
          NSNumber(value: ParakeetUltraSTT.decoderHiddenSize),
        ],
        dataType: .float32)
      let encoderStep = try MLMultiArray(
        shape: [1, NSNumber(value: ParakeetUltraSTT.encoderHiddenSize), 1],
        dataType: .float32)

      decoderTargetLength.withUnsafeMutableBytes { raw, _ in
        raw.baseAddress?.assumingMemoryBound(to: Int32.self)[0] = 1
      }

      return TensorPool(
        audioSignal: audioSignal,
        audioLength: audioLength,
        decoderTargets: decoderTargets,
        decoderTargetLength: decoderTargetLength,
        decoderH: decoderH,
        decoderC: decoderC,
        encoderStep: encoderStep)
    }
  }

  private let paths: VoiceModelPaths
  private var models: Models?
  private var pool: TensorPool?
  private var vocab: [String] = []
  private var loaded = false

  public init(paths: VoiceModelPaths = VoiceModelPaths()) {
    self.paths = paths
  }

  public init(modelDir: String) {
    self.paths = VoiceModelPaths(modelDir: modelDir)
  }

  /// True once all 4 CoreML bundles and vocabulary are loaded and warmed up.
  public var isLoaded: Bool { loaded }

  public func healthCheck() async -> ProviderHealth {
    let report = paths.validate()
    guard Self.isSupportedOnCurrentOS else {
      return ProviderHealth(
        available: false,
        locality: .local,
        detail: "Parakeet Ultra CoreML dictation requires macOS 14.0 or later.",
        missingFiles: report.missingRequiredFiles)
    }
    guard report.parakeetReady else {
      return ProviderHealth(
        available: false,
        locality: .local,
        detail: "Parakeet Ultra models missing in \(paths.rootURL.path).",
        missingFiles: report.missingRequiredFiles)
    }
    return ProviderHealth(
      available: true,
      locality: .local,
      detail: "Parakeet Ultra models ready in \(paths.rootURL.path).")
  }

  /// Loads all 4 Parakeet CoreML bundles and executes one short dummy pass so ANE graph compilation
  /// finishes before the user's first dictation.
  public func prewarm() async throws {
    guard #available(macOS 14.0, *) else {
      throw DictationPipelineError.unsupportedOS(minimumVersion: "macOS 14.0")
    }
    guard !loaded else { return }

    let report = paths.validate()
    guard report.parakeetReady else {
      throw DictationPipelineError.missingModelFiles(report.missingRequiredFiles)
    }

    let loadedVocab = try loadVocabulary(from: paths.vocabURL)
    let preprocessor = try loadModel(
      at: paths.preprocessorURL,
      computeUnits: .cpuOnly,
      allowLowPrecisionGPU: false)
    let encoder = try loadModel(
      at: paths.encoderURL,
      computeUnits: .cpuAndNeuralEngine,
      allowLowPrecisionGPU: true)
    let decoder = try loadModel(
      at: paths.decoderURL,
      computeUnits: .cpuOnly,
      allowLowPrecisionGPU: false)
    let joint = try loadModel(
      at: paths.jointURL,
      computeUnits: .cpuOnly,
      allowLowPrecisionGPU: false)
    let tensorPool = try TensorPool.make()

    self.vocab = loadedVocab
    self.models = Models(
      preprocessor: preprocessor,
      encoder: encoder,
      decoder: decoder,
      joint: joint)
    self.pool = tensorPool

    // Warm up Preprocessor -> Encoder -> Decoder -> Joint with 0.1 s silence.
    _ = try runInference(samples: [Float](repeating: 0, count: 1_600))
    self.loaded = true
  }

  /// Transcribes a `<= 15.0 s` 16 kHz mono PCM buffer into detokenized NFC text.
  public func transcribe(
    samples: [Float],
    sampleRate: Int = VoiceAudioFormat.sampleRate
  ) async throws -> STTResult {
    guard #available(macOS 14.0, *) else {
      throw DictationPipelineError.unsupportedOS(minimumVersion: "macOS 14.0")
    }
    guard !samples.isEmpty else {
      return STTResult(text: "", tokenCount: 0, durationMs: 0)
    }
    guard sampleRate == VoiceAudioFormat.sampleRate else {
      throw DictationPipelineError.inferenceFailed(
        stage: "input",
        detail:
          "Parakeet Ultra requires \(VoiceAudioFormat.sampleRate) Hz PCM, got \(sampleRate) Hz.")
    }
    if !loaded {
      try await prewarm()
    }
    return try runInference(samples: samples)
  }

  // MARK: - CoreML Loading & Execution

  @available(macOS 14.0, *)
  private func loadModel(
    at url: URL,
    computeUnits: MLComputeUnits,
    allowLowPrecisionGPU: Bool
  ) throws -> MLModel {
    let config = MLModelConfiguration()
    config.computeUnits = computeUnits
    config.allowLowPrecisionAccumulationOnGPU = allowLowPrecisionGPU
    do {
      return try MLModel(contentsOf: url, configuration: config)
    } catch {
      throw DictationPipelineError.modelLoadFailed(
        model: url.lastPathComponent,
        detail: error.localizedDescription)
    }
  }

  private func loadVocabulary(from url: URL) throws -> [String] {
    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch {
      throw DictationPipelineError.modelLoadFailed(
        model: url.lastPathComponent,
        detail: error.localizedDescription)
    }
    let decoded: [String: String]
    do {
      decoded = try JSONDecoder().decode([String: String].self, from: data)
    } catch {
      throw DictationPipelineError.modelLoadFailed(
        model: url.lastPathComponent,
        detail: "Invalid vocabulary JSON: \(error.localizedDescription)")
    }

    var table = [String](repeating: "", count: Self.vocabSize)
    for (key, value) in decoded {
      if let id = Int(key), id >= 0, id < Self.vocabSize {
        table[id] = value
      }
    }
    return table
  }

  @available(macOS 14.0, *)
  private func runInference(samples: [Float]) throws -> STTResult {
    guard let models, let pool else {
      throw DictationPipelineError.inferenceFailed(stage: "setup", detail: "Models not loaded.")
    }

    let clock = ContinuousClock()
    let start = clock.now

    let effectiveCount = min(samples.count, VoiceAudioFormat.maxChunkSamples)

    fillAudioSignal(samples, effectiveCount: effectiveCount, into: pool.audioSignal)
    writeInt32Scalar(Int32(effectiveCount), into: pool.audioLength)

    // 1. Preprocessor: PCM [1, 240000] -> mel [1, 128, 1501], mel_length [1]
    let preOut: any MLFeatureProvider
    do {
      let preInput = try MLDictionaryFeatureProvider(dictionary: [
        "audio_signal": MLFeatureValue(multiArray: pool.audioSignal),
        "audio_length": MLFeatureValue(multiArray: pool.audioLength),
      ])
      preOut = try models.preprocessor.prediction(from: preInput)
    } catch {
      throw DictationPipelineError.inferenceFailed(
        stage: "preprocessor", detail: error.localizedDescription)
    }

    guard let mel = preOut.featureValue(for: "mel")?.multiArrayValue,
      let melLength = preOut.featureValue(for: "mel_length")?.multiArrayValue
    else {
      throw DictationPipelineError.inferenceFailed(
        stage: "preprocessor",
        detail: "Missing output tensors (mel, mel_length).")
    }

    // 2. Encoder (ANE): mel [1, 128, 1501] -> encoder [1, 1024, 188], encoder_length [1]
    let encOut: any MLFeatureProvider
    do {
      let encInput = try MLDictionaryFeatureProvider(dictionary: [
        "mel": MLFeatureValue(multiArray: mel),
        "mel_length": MLFeatureValue(multiArray: melLength),
      ])
      encOut = try models.encoder.prediction(from: encInput)
    } catch {
      throw DictationPipelineError.inferenceFailed(
        stage: "encoder", detail: error.localizedDescription)
    }

    guard let encoderTensor = encOut.featureValue(for: "encoder")?.multiArrayValue,
      let encoderLengthTensor = encOut.featureValue(for: "encoder_length")?.multiArrayValue
    else {
      throw DictationPipelineError.inferenceFailed(
        stage: "encoder",
        detail: "Missing output tensors (encoder, encoder_length).")
    }

    let encLen = min(max(Int(readInt32Scalar(encoderLengthTensor)), 0), Self.encoderMaxFrames)
    guard encLen > 0 else {
      let elapsedMs = durationMillis(start.duration(to: clock.now))
      return STTResult(text: "", tokenCount: 0, durationMs: elapsedMs)
    }

    // 3. TDT Greedy Decode Loop (Decoder + JointDecisionv3 on CPU)
    let tokens = try greedyDecodeTDT(
      encoderTensor: encoderTensor,
      encoderLength: encLen,
      models: models,
      pool: pool)

    let text = VoiceTextNormalizer.detokenize(tokens.map(\.text))
    let elapsedMs = durationMillis(start.duration(to: clock.now))

    return STTResult(text: text, tokenCount: tokens.count, durationMs: elapsedMs)
  }

  @available(macOS 14.0, *)
  private func greedyDecodeTDT(
    encoderTensor: MLMultiArray,
    encoderLength: Int,
    models: Models,
    pool: TensorPool
  ) throws -> [DecodedToken] {
    zeroFloat32Tensor(pool.decoderH)
    zeroFloat32Tensor(pool.decoderC)

    // Initial blank priming pass through Decoder.
    var decoderStep = try stepDecoder(
      tokenID: Self.blankTokenID,
      models: models,
      pool: pool)

    let encoderStrides = encoderTensor.strides.map(\.intValue)
    guard encoderStrides.count >= 3 else {
      throw DictationPipelineError.inferenceFailed(
        stage: "decode",
        detail: "Unexpected encoder rank \(encoderStrides.count); expected 3 ([1, 1024, 188]).")
    }
    let encHiddenStride = encoderStrides[1]
    let encTimeStride = encoderStrides[2]
    let stepHiddenStride =
      pool.encoderStep.strides.count >= 2
      ? pool.encoderStep.strides[1].intValue : 1

    var tokens: [DecodedToken] = []
    tokens.reserveCapacity(64)

    var t = 0
    var lastCopiedFrame = -1
    var emittedAtStep = 0

    while t < encoderLength {
      if t != lastCopiedFrame {
        copyEncoderColumn(
          from: encoderTensor,
          frameIndex: t,
          srcHiddenStride: encHiddenStride,
          srcTimeStride: encTimeStride,
          into: pool.encoderStep,
          dstHiddenStride: stepHiddenStride)
        lastCopiedFrame = t
      }

      let jointOut: any MLFeatureProvider
      do {
        let jointInput = try MLDictionaryFeatureProvider(dictionary: [
          "encoder_step": MLFeatureValue(multiArray: pool.encoderStep),
          "decoder_step": MLFeatureValue(multiArray: decoderStep),
        ])
        jointOut = try models.joint.prediction(from: jointInput)
      } catch {
        throw DictationPipelineError.inferenceFailed(
          stage: "joint", detail: error.localizedDescription)
      }

      guard let tokenIDTensor = jointOut.featureValue(for: "token_id")?.multiArrayValue,
        let durationTensor = jointOut.featureValue(for: "duration")?.multiArrayValue
      else {
        throw DictationPipelineError.inferenceFailed(
          stage: "joint",
          detail: "Missing output tensors (token_id, duration).")
      }

      let tokenID = readInt32Scalar(tokenIDTensor)
      let tokenProb =
        jointOut.featureValue(for: "token_prob")?.multiArrayValue
        .map(readFloat32Scalar) ?? 1.0
      let duration = min(max(Int(readInt32Scalar(durationTensor)), 0), Self.maxDurationStep)

      if tokenID == Self.blankTokenID {
        t += max(duration, 1)
        emittedAtStep = 0
      } else if tokenID >= 0, Int(tokenID) < Self.vocabSize {
        let piece = vocab[Int(tokenID)]
        tokens.append(
          DecodedToken(
            id: tokenID,
            text: piece,
            frameIndex: t,
            probability: tokenProb.isFinite ? tokenProb : 1.0))

        if tokens.count >= Self.maxTotalTokens {
          break
        }

        decoderStep = try stepDecoder(
          tokenID: tokenID,
          models: models,
          pool: pool)

        if duration > 0 {
          t += duration
          emittedAtStep = 0
        } else {
          emittedAtStep += 1
          if emittedAtStep >= Self.maxSymbolsPerStep {
            t += 1
            emittedAtStep = 0
          }
        }
      } else {
        t += max(duration, 1)
        emittedAtStep = 0
      }
    }

    return tokens
  }

  @available(macOS 14.0, *)
  private func stepDecoder(
    tokenID: Int32,
    models: Models,
    pool: TensorPool
  ) throws -> MLMultiArray {
    writeInt32Scalar(tokenID, into: pool.decoderTargets)
    let out: any MLFeatureProvider
    do {
      let input = try MLDictionaryFeatureProvider(dictionary: [
        "targets": MLFeatureValue(multiArray: pool.decoderTargets),
        "target_length": MLFeatureValue(multiArray: pool.decoderTargetLength),
        "h_in": MLFeatureValue(multiArray: pool.decoderH),
        "c_in": MLFeatureValue(multiArray: pool.decoderC),
      ])
      out = try models.decoder.prediction(from: input)
    } catch {
      throw DictationPipelineError.inferenceFailed(
        stage: "decoder", detail: error.localizedDescription)
    }

    guard let decoderStep = out.featureValue(for: "decoder")?.multiArrayValue,
      let hOut = out.featureValue(for: "h_out")?.multiArrayValue,
      let cOut = out.featureValue(for: "c_out")?.multiArrayValue
    else {
      throw DictationPipelineError.inferenceFailed(
        stage: "decoder",
        detail: "Missing output tensors (decoder, h_out, c_out).")
    }

    copyLSTMState(from: hOut, into: pool.decoderH)
    copyLSTMState(from: cOut, into: pool.decoderC)
    return decoderStep
  }

  // MARK: - Stride-Aware Tensor Helpers

  private func fillAudioSignal(_ samples: [Float], effectiveCount: Int, into target: MLMultiArray) {
    let total = VoiceAudioFormat.maxChunkSamples
    let stride = target.strides.last?.intValue ?? 1
    var low: Float = -1.0
    var high: Float = 1.0

    target.withUnsafeMutableBytes { raw, _ in
      guard let dst = raw.baseAddress?.assumingMemoryBound(to: Float32.self) else { return }
      if stride == 1 {
        if effectiveCount > 0 {
          samples.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            vDSP_vclip(base, 1, &low, &high, dst, 1, vDSP_Length(effectiveCount))
          }
        }
        let remainder = total - effectiveCount
        if remainder > 0 {
          vDSP_vclr(dst + effectiveCount, 1, vDSP_Length(remainder))
        }
      } else {
        for i in 0..<effectiveCount {
          let s = samples[i]
          dst[i * stride] = s.isFinite ? min(max(s, -1.0), 1.0) : 0
        }
        for i in effectiveCount..<total {
          dst[i * stride] = 0
        }
      }
    }
  }

  private func copyEncoderColumn(
    from encoder: MLMultiArray,
    frameIndex: Int,
    srcHiddenStride: Int,
    srcTimeStride: Int,
    into step: MLMultiArray,
    dstHiddenStride: Int
  ) {
    let hidden = Self.encoderHiddenSize
    let frameBaseOffset = frameIndex * srcTimeStride

    switch encoder.dataType {
    case .float32:
      encoder.withUnsafeBytes { srcRaw in
        step.withUnsafeMutableBytes { dstRaw, _ in
          guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: Float32.self),
            let dst = dstRaw.baseAddress?.assumingMemoryBound(to: Float32.self)
          else { return }
          for h in 0..<hidden {
            dst[h * dstHiddenStride] = src[h * srcHiddenStride + frameBaseOffset]
          }
        }
      }
    case .float16:
      #if arch(arm64)
        encoder.withUnsafeBytes { srcRaw in
          step.withUnsafeMutableBytes { dstRaw, _ in
            guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: Float16.self),
              let dst = dstRaw.baseAddress?.assumingMemoryBound(to: Float32.self)
            else { return }
            for h in 0..<hidden {
              dst[h * dstHiddenStride] = Float32(src[h * srcHiddenStride + frameBaseOffset])
            }
          }
        }
      #else
        step.withUnsafeMutableBytes { dstRaw, _ in
          guard let dst = dstRaw.baseAddress?.assumingMemoryBound(to: Float32.self) else { return }
          for h in 0..<hidden {
            dst[h * dstHiddenStride] =
              encoder[[0, NSNumber(value: h), NSNumber(value: frameIndex)]].floatValue
          }
        }
      #endif
    default:
      step.withUnsafeMutableBytes { dstRaw, _ in
        guard let dst = dstRaw.baseAddress?.assumingMemoryBound(to: Float32.self) else { return }
        for h in 0..<hidden {
          dst[h * dstHiddenStride] =
            encoder[[0, NSNumber(value: h), NSNumber(value: frameIndex)]].floatValue
        }
      }
    }
  }

  private func copyLSTMState(from source: MLMultiArray, into destination: MLMultiArray) {
    let layers = Self.decoderLayers
    let hidden = Self.decoderHiddenSize
    let srcStrides = source.strides.map(\.intValue)
    let dstStrides = destination.strides.map(\.intValue)
    let srcLayerStride = srcStrides.first ?? hidden
    let srcHiddenStride = srcStrides.last ?? 1
    let dstLayerStride = dstStrides.first ?? hidden
    let dstHiddenStride = dstStrides.last ?? 1

    switch source.dataType {
    case .float32:
      source.withUnsafeBytes { srcRaw in
        destination.withUnsafeMutableBytes { dstRaw, _ in
          guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: Float32.self),
            let dst = dstRaw.baseAddress?.assumingMemoryBound(to: Float32.self)
          else { return }
          if srcLayerStride == hidden && srcHiddenStride == 1
            && dstLayerStride == hidden && dstHiddenStride == 1
          {
            dst.update(from: src, count: layers * hidden)
          } else {
            for layer in 0..<layers {
              let srcLayerBase = layer * srcLayerStride
              let dstLayerBase = layer * dstLayerStride
              for h in 0..<hidden {
                dst[dstLayerBase + h * dstHiddenStride] = src[srcLayerBase + h * srcHiddenStride]
              }
            }
          }
        }
      }
    case .float16:
      #if arch(arm64)
        source.withUnsafeBytes { srcRaw in
          destination.withUnsafeMutableBytes { dstRaw, _ in
            guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: Float16.self),
              let dst = dstRaw.baseAddress?.assumingMemoryBound(to: Float32.self)
            else { return }
            for layer in 0..<layers {
              let srcLayerBase = layer * srcLayerStride
              let dstLayerBase = layer * dstLayerStride
              for h in 0..<hidden {
                dst[dstLayerBase + h * dstHiddenStride] = Float32(
                  src[srcLayerBase + h * srcHiddenStride])
              }
            }
          }
        }
      #else
        destination.withUnsafeMutableBytes { dstRaw, _ in
          guard let dst = dstRaw.baseAddress?.assumingMemoryBound(to: Float32.self) else { return }
          for layer in 0..<layers {
            let dstLayerBase = layer * dstLayerStride
            for h in 0..<hidden {
              dst[dstLayerBase + h * dstHiddenStride] =
                source[[NSNumber(value: layer), 0, NSNumber(value: h)]].floatValue
            }
          }
        }
      #endif
    default:
      destination.withUnsafeMutableBytes { dstRaw, _ in
        guard let dst = dstRaw.baseAddress?.assumingMemoryBound(to: Float32.self) else { return }
        for layer in 0..<layers {
          let dstLayerBase = layer * dstLayerStride
          for h in 0..<hidden {
            dst[dstLayerBase + h * dstHiddenStride] =
              source[[NSNumber(value: layer), 0, NSNumber(value: h)]].floatValue
          }
        }
      }
    }
  }

  private func zeroFloat32Tensor(_ array: MLMultiArray) {
    let layers = Self.decoderLayers
    let hidden = Self.decoderHiddenSize
    let strides = array.strides.map(\.intValue)
    let layerStride = strides.first ?? hidden
    let hiddenStride = strides.last ?? 1

    array.withUnsafeMutableBytes { raw, _ in
      guard let dst = raw.baseAddress?.assumingMemoryBound(to: Float32.self) else { return }
      if layerStride == hidden && hiddenStride == 1 {
        vDSP_vclr(dst, 1, vDSP_Length(layers * hidden))
      } else {
        for layer in 0..<layers {
          let base = layer * layerStride
          for h in 0..<hidden {
            dst[base + h * hiddenStride] = 0
          }
        }
      }
    }
  }

  private func writeInt32Scalar(_ value: Int32, into array: MLMultiArray) {
    array.withUnsafeMutableBytes { raw, _ in
      raw.baseAddress?.assumingMemoryBound(to: Int32.self)[0] = value
    }
  }

  private func readInt32Scalar(_ array: MLMultiArray) -> Int32 {
    switch array.dataType {
    case .int32:
      return array.withUnsafeBytes { raw in
        raw.baseAddress?.assumingMemoryBound(to: Int32.self)[0] ?? 0
      }
    default:
      return array[0].int32Value
    }
  }

  private func readFloat32Scalar(_ array: MLMultiArray) -> Float {
    switch array.dataType {
    case .float32:
      return array.withUnsafeBytes { raw in
        raw.baseAddress?.assumingMemoryBound(to: Float32.self)[0] ?? 0
      }
    case .float16:
      #if arch(arm64)
        return array.withUnsafeBytes { raw in
          guard let ptr = raw.baseAddress?.assumingMemoryBound(to: Float16.self) else { return 0 }
          return Float(ptr[0])
        }
      #else
        return array[0].floatValue
      #endif
    default:
      return array[0].floatValue
    }
  }

  private func durationMillis(_ duration: Duration) -> Double {
    let comps = duration.components
    return Double(comps.seconds) * 1_000.0 + Double(comps.attoseconds) / 1e15
  }
}

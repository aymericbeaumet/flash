@preconcurrency import CoreML
import FlashCore
import Foundation

/// Local Silero VAD v6.2.1 (`256 ms` unified CoreML model) running on CPU with reusable
/// `MLMultiArray` state buffers and automatic energy-RMS fallback when the model bundle is absent.
public final class SileroVAD: VADProvider, @unchecked Sendable {
  public let id = "silero_vad"
  public let locality: ExecutionLocality = .local

  private static let stateSize = 128

  private let modelURL: URL
  private let energyFallbackThresholdRMS: Float
  private let lock = NSLock()

  private var model: MLModel?
  private var audioInputArray: MLMultiArray?
  private var hiddenStateArray: MLMultiArray?
  private var cellStateArray: MLMultiArray?
  private var contextSamples = [Float](repeating: 0, count: VoiceAudioFormat.sileroContextSamples)
  private var initialized = false
  private var usingEnergyFallback = false

  public init(
    modelURL: URL,
    energyFallbackThresholdRMS: Float = 0.015
  ) {
    self.modelURL = modelURL
    self.energyFallbackThresholdRMS = max(energyFallbackThresholdRMS, 1e-4)
  }

  public init(
    paths: VoiceModelPaths = VoiceModelPaths(),
    energyFallbackThresholdRMS: Float = 0.015
  ) {
    self.modelURL = paths.sileroVADURL
    self.energyFallbackThresholdRMS = max(energyFallbackThresholdRMS, 1e-4)
  }

  /// True once `prewarm()` or the first inference loaded the CoreML model instead of RMS fallback.
  public var isUsingCoreML: Bool {
    lock.lock()
    defer { lock.unlock() }
    return initialized && !usingEnergyFallback && model != nil
  }

  public func healthCheck() async -> ProviderHealth {
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: modelURL.path, isDirectory: &isDir),
      isDir.boolValue
    {
      return ProviderHealth(
        available: true,
        locality: .local,
        detail: "Silero VAD CoreML model ready.")
    }
    return ProviderHealth(
      available: false,
      locality: .local,
      detail: "Silero VAD CoreML model missing; energy RMS fallback active.",
      missingFiles: ["silero-vad/silero-vad-unified-256ms-v6.2.1.mlmodelc"])
  }

  public func prewarm() async throws {
    try ensureInitialized()
  }

  public func reset() {
    lock.lock()
    defer { lock.unlock() }
    resetBuffersLocked()
  }

  public func speechProbability(for samples: [Float]) throws -> Float {
    guard !samples.isEmpty else { return 0 }
    try ensureInitialized()

    lock.lock()
    defer { lock.unlock() }

    if usingEnergyFallback {
      return VoiceAudioDSP.energySpeechProbability(
        samples, thresholdRMS: energyFallbackThresholdRMS)
    }

    let step = VoiceAudioFormat.sileroFrameSamples
    if samples.count == step {
      return try runSingleFrameLocked(samples)
    }
    if samples.count < step {
      var padded = [Float](repeating: 0, count: step)
      padded.replaceSubrange(0..<samples.count, with: samples)
      return try runSingleFrameLocked(padded)
    }

    var maxProbability: Float = 0
    var offset = 0
    while offset < samples.count {
      let end = min(offset + step, samples.count)
      let slice = Array(samples[offset..<end])
      let probability: Float
      if slice.count == step {
        probability = try runSingleFrameLocked(slice)
      } else {
        var padded = [Float](repeating: 0, count: step)
        padded.replaceSubrange(0..<slice.count, with: slice)
        probability = try runSingleFrameLocked(padded)
      }
      if probability > maxProbability {
        maxProbability = probability
      }
      offset = end
    }
    return maxProbability
  }

  // MARK: - Private

  private func ensureInitialized() throws {
    lock.lock()
    if initialized {
      lock.unlock()
      return
    }
    lock.unlock()

    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: modelURL.path, isDirectory: &isDir),
      isDir.boolValue
    else {
      lock.lock()
      defer { lock.unlock() }
      if !initialized {
        usingEnergyFallback = true
        initialized = true
      }
      return
    }

    let loadedModel: MLModel
    let audioInput: MLMultiArray
    let hidden: MLMultiArray
    let cell: MLMultiArray
    do {
      let config = MLModelConfiguration()
      config.computeUnits = .cpuOnly
      loadedModel = try MLModel(contentsOf: modelURL, configuration: config)
      audioInput = try MLMultiArray(
        shape: [1, NSNumber(value: VoiceAudioFormat.sileroInputSamples)],
        dataType: .float32)
      hidden = try MLMultiArray(
        shape: [1, NSNumber(value: Self.stateSize)],
        dataType: .float32)
      cell = try MLMultiArray(
        shape: [1, NSNumber(value: Self.stateSize)],
        dataType: .float32)
    } catch {
      throw DictationPipelineError.modelLoadFailed(
        model: modelURL.lastPathComponent,
        detail: error.localizedDescription)
    }

    lock.lock()
    defer { lock.unlock() }
    guard !initialized else { return }
    self.model = loadedModel
    self.audioInputArray = audioInput
    self.hiddenStateArray = hidden
    self.cellStateArray = cell
    self.usingEnergyFallback = false
    self.initialized = true

    resetBuffersLocked()
    // One zero-frame warmup pass ensures CoreML initializes its CPU runtime before dictation starts.
    _ = try runSingleFrameLocked([Float](repeating: 0, count: VoiceAudioFormat.sileroFrameSamples))
    resetBuffersLocked()
  }

  private func resetBuffersLocked() {
    contextSamples = [Float](repeating: 0, count: VoiceAudioFormat.sileroContextSamples)
    if let audioInputArray {
      zeroFloat32Array(audioInputArray, count: VoiceAudioFormat.sileroInputSamples)
    }
    if let hiddenStateArray {
      zeroFloat32Array(hiddenStateArray, count: Self.stateSize)
    }
    if let cellStateArray {
      zeroFloat32Array(cellStateArray, count: Self.stateSize)
    }
  }

  private func runSingleFrameLocked(_ frame: [Float]) throws -> Float {
    guard let model, let audioInputArray, let hiddenStateArray, let cellStateArray else {
      return VoiceAudioDSP.energySpeechProbability(frame, thresholdRMS: energyFallbackThresholdRMS)
    }

    writeSileroInput(context: contextSamples, frame: frame, into: audioInputArray)
    let contextStart = max(0, frame.count - VoiceAudioFormat.sileroContextSamples)
    contextSamples = Array(frame[contextStart...])

    let provider = try MLDictionaryFeatureProvider(dictionary: [
      "audio_input": MLFeatureValue(multiArray: audioInputArray),
      "hidden_state": MLFeatureValue(multiArray: hiddenStateArray),
      "cell_state": MLFeatureValue(multiArray: cellStateArray),
    ])
    let output: any MLFeatureProvider
    do {
      output = try model.prediction(from: provider)
    } catch {
      throw DictationPipelineError.inferenceFailed(
        stage: "silero-vad", detail: error.localizedDescription)
    }

    guard let newHidden = output.featureValue(for: "new_hidden_state")?.multiArrayValue,
      let newCell = output.featureValue(for: "new_cell_state")?.multiArrayValue,
      let vadOutput = output.featureValue(for: "vad_output")?.multiArrayValue
    else {
      throw DictationPipelineError.inferenceFailed(
        stage: "silero-vad",
        detail: "Missing expected output tensors (vad_output, new_hidden_state, new_cell_state).")
    }

    copy1DState(from: newHidden, into: hiddenStateArray, count: Self.stateSize)
    copy1DState(from: newCell, into: cellStateArray, count: Self.stateSize)

    let probability = readFirstFloat32(from: vadOutput)
    guard probability.isFinite else { return 0 }
    return min(max(probability, 0), 1)
  }

  private func zeroFloat32Array(_ array: MLMultiArray, count: Int) {
    let stride = array.strides.last?.intValue ?? 1
    array.withUnsafeMutableBytes { rawBuffer, _ in
      guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: Float32.self) else { return }
      if stride == 1 {
        base.initialize(repeating: 0, count: count)
      } else {
        for i in 0..<count {
          base[i * stride] = 0
        }
      }
    }
  }

  private func writeSileroInput(context: [Float], frame: [Float], into target: MLMultiArray) {
    let stride = target.strides.last?.intValue ?? 1
    let contextCount = min(context.count, VoiceAudioFormat.sileroContextSamples)
    let frameCount = min(frame.count, VoiceAudioFormat.sileroFrameSamples)

    target.withUnsafeMutableBytes { rawBuffer, _ in
      guard let dst = rawBuffer.baseAddress?.assumingMemoryBound(to: Float32.self) else { return }
      if stride == 1 {
        context.withUnsafeBufferPointer { src in
          if let base = src.baseAddress, contextCount > 0 {
            dst.update(from: base, count: contextCount)
          }
        }
        frame.withUnsafeBufferPointer { src in
          if let base = src.baseAddress, frameCount > 0 {
            (dst + VoiceAudioFormat.sileroContextSamples).update(from: base, count: frameCount)
          }
        }
      } else {
        for i in 0..<contextCount {
          dst[i * stride] = context[i]
        }
        for i in 0..<frameCount {
          dst[(VoiceAudioFormat.sileroContextSamples + i) * stride] = frame[i]
        }
      }
    }
  }

  private func copy1DState(from source: MLMultiArray, into destination: MLMultiArray, count: Int) {
    let srcStride = source.strides.last?.intValue ?? 1
    let dstStride = destination.strides.last?.intValue ?? 1

    switch source.dataType {
    case .float32:
      source.withUnsafeBytes { srcRaw in
        destination.withUnsafeMutableBytes { dstRaw, _ in
          guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: Float32.self),
            let dst = dstRaw.baseAddress?.assumingMemoryBound(to: Float32.self)
          else { return }
          if srcStride == 1 && dstStride == 1 {
            dst.update(from: src, count: count)
          } else {
            for i in 0..<count {
              dst[i * dstStride] = src[i * srcStride]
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
            for i in 0..<count {
              dst[i * dstStride] = Float32(src[i * srcStride])
            }
          }
        }
      #else
        destination.withUnsafeMutableBytes { dstRaw, _ in
          guard let dst = dstRaw.baseAddress?.assumingMemoryBound(to: Float32.self) else { return }
          for i in 0..<count {
            dst[i * dstStride] = source[[0, NSNumber(value: i)]].floatValue
          }
        }
      #endif
    default:
      destination.withUnsafeMutableBytes { dstRaw, _ in
        guard let dst = dstRaw.baseAddress?.assumingMemoryBound(to: Float32.self) else { return }
        for i in 0..<count {
          dst[i * dstStride] = source[[0, NSNumber(value: i)]].floatValue
        }
      }
    }
  }

  private func readFirstFloat32(from array: MLMultiArray) -> Float {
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
}

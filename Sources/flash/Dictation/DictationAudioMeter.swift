import CoreGraphics
import FlashProviders
import Foundation

/// Optional per-glyph luminance choreography rendered inside the mode pill
/// while dictation is active. Value-compared inside `StatusRunRenderer.PaintSnapshot`
/// so unchanged frames skip CoreText redraws.
enum ModePillDictationVisual: Equatable, Sendable {
  case none
  /// Per-bar normalized equalizer levels (`0...1`) so active voice bars brighten
  /// above the calm baseline track while speaking.
  case levelBars([Float])
  /// Centered Braille orbital loading spinner rendered while transcribing or
  /// enhancing; `phase` drives a gentle luminance pulse, and `eightDot` selects
  /// the 8-dot (`⣿`) vs 6-dot (`⠿`) reference cell for exact vertical centering.
  case loadingSpinner(phase: Int, eightDot: Bool)
}

/// Pure, deterministic perceptual DSP meter transforming raw 16 kHz speech
/// frames into a smooth 7-bar center-weighted voice equalizer.
///
/// Signal chain per tick:
/// 1. Hybrid RMS + crest-peak broadband energy (`0.72 * rmsDB + 0.28 * peakDB`)
///    paired with seven Mel-spaced `vDSP.DCT` speech bands (`110 Hz` – `6.4 kHz`)
///    compensated for natural human speech rolloff (`0` to `+8.5 dB` tilt).
/// 2. Adaptive ambient noise-floor tracker (fast drop in quiet rooms, gentle
///    capped rise on steady fan/AC hum so room noise settles cleanly without
///    desensitizing real speech).
/// 3. Soft AGC speech-ceiling tracker so whispers on a laptop mic and loud
///    close-mic speech both use the full 8-step vertical bar range.
/// 4. Smoothstep soft-knee noise gate (`5 dB` knee) + Stevens perceptual power
///    compression (`pow(x, 0.72)`).
/// 5. Center-out speech band layout (`[b5, b3, b1, b2, b0, b4, b6]`) with light
///    neighbor cohesion and asymmetric VU ballistics (fast attack, smooth
///    exponential release).
struct DictationAudioMeter: Equatable, Sendable {
  static let barCount = VoiceAudioDSP.SpeechFrameMetrics.bandCount

  struct Reading: Equatable, Sendable {
    var level: Float
    var bars: [Float]
    var frame: Int
  }

  /// Per-band speech tilt pre-emphasis (dB) compensating the natural `-6 dB/oct`
  /// rolloff of human voice so formants and consonants dance beside vowels.
  private static let bandTiltDB: [Float] = [0.0, 0.0, 1.0, 2.5, 4.5, 6.5, 8.5]

  /// Center-out arrangement of the 7 Mel voice bands (`0` = 110–250 Hz .. `6` = 3.6–6.4 kHz):
  /// core vowel F1 at center, pitch/warmth on inner flanks, F2 articulation on
  /// mid flanks, and presence/sibilants sparkling at the outer edges.
  static let centerOutBandOrder: [Int] = [5, 3, 1, 2, 0, 4, 6]

  private static let silenceDB: Float = -90.0
  private static let initialFloorDB: Float = -54.0
  private static let maxAdaptiveFloorDB: Float = -34.0
  private static let minAdaptiveFloorDB: Float = -72.0
  private static let initialCeilingDB: Float = -16.0
  private static let minCeilingDB: Float = -24.0
  private static let maxCeilingDB: Float = -2.0
  private static let gateHeadroomDB: Float = 2.5
  private static let gateKneeDB: Float = 5.0
  private static let minDynamicSpanDB: Float = 20.0
  private static let perceptualGamma: Float = 0.72
  private static let broadbandBlend: Float = 0.22
  private static let attackAlpha: Float = 0.74
  private static let releaseAlpha: Float = 0.24
  private static let zeroSnapThreshold: Float = 0.015

  private var pendingRMS: Float = 0
  private var pendingPeak: Float = 0
  private var pendingBands: [Float] = Array(repeating: 0, count: barCount)
  private var hasPendingAudio = false

  private(set) var broadbandFloorDB: Float = initialFloorDB
  private(set) var bandFloorsDB: [Float] = Array(repeating: initialFloorDB, count: barCount)
  private(set) var ceilingDB: Float = initialCeilingDB

  private(set) var smoothedLevel: Float = 0
  private(set) var smoothedBars: [Float] = Array(repeating: 0, count: barCount)
  private(set) var tickCount: Int = 0

  /// Folds one incoming PCM callback's spectral metrics into the pending peak
  /// bucket so fast syllable/consonant attacks between 50 ms UI ticks are never lost.
  mutating func ingest(_ metrics: VoiceAudioDSP.SpeechFrameMetrics) {
    hasPendingAudio = true
    if metrics.rms > pendingRMS { pendingRMS = metrics.rms }
    if metrics.peak > pendingPeak { pendingPeak = metrics.peak }
    for index in 0..<Self.barCount {
      let amplitude = index < metrics.bandAmplitudes.count ? metrics.bandAmplitudes[index] : 0
      if amplitude > pendingBands[index] {
        pendingBands[index] = amplitude
      }
    }
  }

  /// Convenience entry point computing `VoiceAudioDSP.speechFrameMetrics` directly.
  mutating func ingest(samples: [Float]) {
    ingest(VoiceAudioDSP.speechFrameMetrics(samples))
  }

  /// Advances the perceptual meter by one UI tick (`dt` seconds, default 50 ms / 20 Hz).
  mutating func stepTick(dt: Float = 0.05) -> Reading {
    tickCount &+= 1
    let clampedDt = max(0.005, min(dt, 0.25))

    let frameRMS = pendingRMS
    let framePeak = pendingPeak
    let frameBands = pendingBands
    let hadAudio = hasPendingAudio

    pendingRMS = 0
    pendingPeak = 0
    for index in 0..<Self.barCount { pendingBands[index] = 0 }
    hasPendingAudio = false

    let broadbandDB: Float
    if hadAudio, framePeak > 1e-7 {
      let rmsDB = Self.amplitudeToDB(frameRMS)
      let peakDB = Self.amplitudeToDB(framePeak)
      broadbandDB = 0.72 * rmsDB + 0.28 * peakDB
    } else {
      broadbandDB = Self.silenceDB
    }

    // Update adaptive broadband noise floor only when audio arrived (not on
    // empty inter-callback ticks) so brief buffer cadence jitter never drags
    // the ambient estimate down to -90 dB.
    if hadAudio {
      Self.updateNoiseFloor(&broadbandFloorDB, sampleDB: broadbandDB, dt: clampedDt)
    }

    // Soft AGC ceiling: rises swiftly on loud speech, drifts gently back
    // toward -18 dBFS during quiet passages so quiet talkers stay expressive.
    if broadbandDB > broadbandFloorDB + Self.gateHeadroomDB + Self.gateKneeDB {
      let clampedPeak = min(broadbandDB, Self.maxCeilingDB)
      if clampedPeak > ceilingDB {
        ceilingDB += (clampedPeak - ceilingDB) * 0.35
      }
    }
    let ceilingDecay = 1.5 * clampedDt
    ceilingDB = max(
      Self.minCeilingDB,
      max(broadbandFloorDB + Self.gateHeadroomDB + Self.minDynamicSpanDB, ceilingDB - ceilingDecay))

    let targetBroadband = Self.perceptualLevel(
      signalDB: broadbandDB, floorDB: broadbandFloorDB, ceilingDB: ceilingDB)

    // Compute per-band perceptual levels in frequency order, then arrange center-out.
    var rawBandLevels = [Float](repeating: 0, count: Self.barCount)
    for bandIndex in 0..<Self.barCount {
      let bandAmp = frameBands[bandIndex]
      let bandDB: Float =
        hadAudio && bandAmp > 1e-7
        ? Self.amplitudeToDB(bandAmp) + Self.bandTiltDB[bandIndex]
        : Self.silenceDB
      if hadAudio {
        Self.updateNoiseFloor(&bandFloorsDB[bandIndex], sampleDB: bandDB, dt: clampedDt)
      }
      let bandLevel = Self.perceptualLevel(
        signalDB: bandDB,
        floorDB: bandFloorsDB[bandIndex],
        ceilingDB: max(ceilingDB, bandFloorsDB[bandIndex] + Self.minDynamicSpanDB))
      rawBandLevels[bandIndex] =
        (1 - Self.broadbandBlend) * bandLevel + Self.broadbandBlend * targetBroadband
    }

    var centerOut = [Float](repeating: 0, count: Self.barCount)
    for visualIndex in 0..<Self.barCount {
      centerOut[visualIndex] = rawBandLevels[Self.centerOutBandOrder[visualIndex]]
    }

    // Light spatial neighbor coupling (`0.10 / 0.80 / 0.10`) turns jagged bins
    // into a fluid, cohesive equalizer wave while preserving distinct spectral peaks.
    var coupled = [Float](repeating: 0, count: Self.barCount)
    for index in 0..<Self.barCount {
      let left = index > 0 ? centerOut[index - 1] : centerOut[index] * 0.5
      let right = index + 1 < Self.barCount ? centerOut[index + 1] : centerOut[index] * 0.5
      coupled[index] = min(max(0.80 * centerOut[index] + 0.10 * left + 0.10 * right, 0), 1)
    }

    // Asymmetric VU ballistics: crisp attack on speech onsets, silky decay on pauses.
    smoothedLevel = Self.applyBallistics(
      current: smoothedLevel, target: targetBroadband, dt: clampedDt)
    for index in 0..<Self.barCount {
      smoothedBars[index] = Self.applyBallistics(
        current: smoothedBars[index], target: coupled[index], dt: clampedDt)
    }

    return Reading(level: smoothedLevel, bars: smoothedBars, frame: tickCount)
  }

  private static func amplitudeToDB(_ amplitude: Float) -> Float {
    guard amplitude.isFinite, amplitude > 1e-7 else { return silenceDB }
    return max(silenceDB, 20.0 * log10f(amplitude))
  }

  private static func updateNoiseFloor(_ floorDB: inout Float, sampleDB: Float, dt: Float) {
    let scale = dt / 0.05
    if sampleDB <= silenceDB + 1.0 {
      // Digital zero silence: gently relax toward initial room baseline instead
      // of collapsing to -90 dBFS.
      let alpha = min(0.04 * scale, 0.2)
      floorDB += (initialFloorDB - floorDB) * alpha
      return
    }
    if sampleDB < floorDB {
      let alpha = min(0.18 * scale, 0.5)
      floorDB += (sampleDB - floorDB) * alpha
    } else if sampleDB <= maxAdaptiveFloorDB {
      // Steady low-level ambient noise (laptop fan, AC, mic self-noise below
      // `-34 dBFS`): adapt upward gently so constant background hiss settles
      // to zero, while speech (`> -34 dBFS`) never drags the floor up.
      let alpha = min(0.025 * scale, 0.10)
      floorDB += (sampleDB - floorDB) * alpha
    }
    floorDB = min(max(floorDB, minAdaptiveFloorDB), maxAdaptiveFloorDB)
  }

  private static func perceptualLevel(
    signalDB: Float,
    floorDB: Float,
    ceilingDB: Float
  ) -> Float {
    let gateStart = floorDB + gateHeadroomDB
    let snr = signalDB - gateStart
    guard snr > 0 else { return 0 }

    // Smoothstep soft-knee gate across the first `gateKneeDB` above ambient floor.
    let kneeT = min(max(snr / gateKneeDB, 0), 1)
    let gate = kneeT * kneeT * (3.0 - 2.0 * kneeT)

    let span = max(minDynamicSpanDB, ceilingDB - gateStart)
    let linear = min(max(snr / span, 0), 1)
    let curved = powf(linear, perceptualGamma)
    let value = gate * curved
    return value.isFinite ? min(max(value, 0), 1) : 0
  }

  private static func applyBallistics(current: Float, target: Float, dt: Float) -> Float {
    let referenceAlpha = target > current ? attackAlpha : releaseAlpha
    // Time-constant normalization so 20 Hz and variable test dt behave consistently.
    let alpha = 1.0 - powf(1.0 - referenceAlpha, dt / 0.05)
    let next = current + (target - current) * alpha
    if next < zeroSnapThreshold, target < zeroSnapThreshold {
      return 0
    }
    return next.isFinite ? min(max(next, 0), 1) : 0
  }
}

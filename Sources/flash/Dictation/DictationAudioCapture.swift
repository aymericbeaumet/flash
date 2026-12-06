import AVFoundation
import AudioToolbox
import CoreAudio
import FlashProviders
import Foundation
import os

/// Non-prompting microphone TCC status mapped from `AVAuthorizationStatus`.
enum DictationMicrophoneAuthorization: Equatable, Sendable {
  case authorized
  case notDetermined
  case denied
  case restricted
}

/// Testable seam over `AVCaptureDevice` microphone TCC queries and prompting.
protocol DictationMicrophoneAuthorizing: Sendable {
  func authorizationStatus() -> DictationMicrophoneAuthorization
  func requestAccess(completion: @escaping @Sendable (Bool) -> Void)
}

struct SystemMicrophoneAuthorizer: DictationMicrophoneAuthorizing {
  func authorizationStatus() -> DictationMicrophoneAuthorization {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: return .authorized
    case .notDetermined: return .notDetermined
    case .denied: return .denied
    case .restricted: return .restricted
    @unknown default: return .denied
    }
  }

  func requestAccess(completion: @escaping @Sendable (Bool) -> Void) {
    AVCaptureDevice.requestAccess(for: .audio) { granted in
      completion(granted)
    }
  }
}

/// Errors raised when binding or starting microphone audio capture.
enum DictationAudioCaptureError: Error, LocalizedError, Equatable, Sendable {
  case audioUnitUnavailable
  case deviceBindFailed(OSStatus)
  case invalidInputFormat
  case converterUnavailable
  case engineStartFailed(String)

  var errorDescription: String? {
    switch self {
    case .audioUnitUnavailable:
      return "CoreAudio input audio queue is unavailable."
    case .deviceBindFailed(let status):
      return "Could not bind input device (CoreAudio status \(status))."
    case .invalidInputFormat:
      return "Selected microphone reported an invalid hardware audio format."
    case .converterUnavailable:
      return "Could not initialize 16 kHz mono PCM audio converter."
    case .engineStartFailed(let detail):
      return "Audio capture failed to start: \(detail)"
    }
  }
}

/// Testable seam for 16 kHz mono Float32 PCM microphone streaming.
protocol DictationAudioCapturing: AnyObject, Sendable {
  var isCapturing: Bool { get }
  func start(
    device: AudioInputDeviceDescriptor?,
    onSamples: @escaping @Sendable ([Float]) -> Void
  ) throws
  func stop()
}

/// Streams 16 kHz mono Float32 PCM directly from a chosen CoreAudio input
/// device using an input-only CoreAudio `AudioQueue`.
///
/// Unlike `AVAudioEngine.inputNode`, an input-only `AudioQueue` never touches
/// macOS output devices or creates a full-duplex `CADefaultDeviceAggregate`
/// (avoiding both `kAudioHardwareUnsupportedOperationError` / `1852797029` on
/// input-only microphones and macOS `AVAEHalUtil::GetSubDevices` spin loops
/// when aggregate or multi-output devices exist). Binding a non-default device
/// uses `kAudioQueueProperty_CurrentDevice` by CoreAudio UID without mutating
/// macOS's system default input, and falls back to the system default input if
/// the preferred UID disappears mid-bind.
final class DictationAudioCapture: DictationAudioCapturing, @unchecked Sendable {
  private struct ActiveQueue: @unchecked Sendable {
    let queue: AudioQueueRef
    let running: OSAllocatedUnfairLock<Bool>
  }

  /// Six 32 ms buffers (512 frames @ 16 kHz = 192 ms ring) guarantee fresh PCM
  /// inside every 50 ms (20 Hz) meter tick and align 1:1 with the 512-point DCT.
  private static let bufferCount = 6
  private static let framesPerBuffer: UInt32 = 512
  private static let bytesPerSample = MemoryLayout<Float>.size

  private let lock = OSAllocatedUnfairLock<ActiveQueue?>(initialState: nil)
  private let callbackQueue = DispatchQueue(
    label: "com.flash.dictation.audio-callback", qos: .userInitiated)
  private let teardownQueue = DispatchQueue(
    label: "com.flash.dictation.audio-teardown", qos: .userInitiated)

  var isCapturing: Bool {
    lock.withLock { $0 != nil }
  }

  func start(
    device: AudioInputDeviceDescriptor?,
    onSamples: @escaping @Sendable ([Float]) -> Void
  ) throws {
    // Stop any previous capture synchronously on the caller's background audio
    // queue before opening a new hardware queue.
    disposeActiveQueue(synchronously: true)

    var asbd = AudioStreamBasicDescription(
      mSampleRate: Double(VoiceAudioFormat.sampleRate),
      mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked,
      mBytesPerPacket: UInt32(Self.bytesPerSample),
      mFramesPerPacket: 1,
      mBytesPerFrame: UInt32(Self.bytesPerSample),
      mChannelsPerFrame: 1,
      mBitsPerChannel: UInt32(Self.bytesPerSample * 8),
      mReserved: 0)

    let runningFlag = OSAllocatedUnfairLock(initialState: true)
    var createdQueue: AudioQueueRef?
    let createStatus = AudioQueueNewInputWithDispatchQueue(
      &createdQueue, &asbd, 0, callbackQueue
    ) { queue, buffer, _, _, _ in
      guard runningFlag.withLock({ $0 }) else { return }
      let byteCount = Int(buffer.pointee.mAudioDataByteSize)
      let sampleCount = byteCount / Self.bytesPerSample
      if sampleCount > 0 {
        let ptr = buffer.pointee.mAudioData.bindMemory(to: Float.self, capacity: sampleCount)
        let samples = Array(UnsafeBufferPointer(start: ptr, count: sampleCount))
        onSamples(samples)
      }
      if runningFlag.withLock({ $0 }) {
        AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
      }
    }

    guard createStatus == noErr, let audioQueue = createdQueue else {
      throw DictationAudioCaptureError.engineStartFailed(
        "CoreAudio AudioQueueNewInput status \(createStatus)")
    }

    var committed = false
    defer {
      if !committed {
        runningFlag.withLock { $0 = false }
        AudioQueueStop(audioQueue, true)
        AudioQueueDispose(audioQueue, true)
      }
    }

    // Bind a non-default microphone by CoreAudio UID without changing the
    // system default input. If the preferred device is already the default,
    // skip the redundant property write; if a non-default device vanished or
    // refused binding, fall back cleanly to the system default input.
    if let device, !device.isDefault, !device.uid.isEmpty {
      var deviceUID: CFString = device.uid as CFString
      let bindStatus = withUnsafePointer(to: &deviceUID) { pointer in
        AudioQueueSetProperty(
          audioQueue,
          kAudioQueueProperty_CurrentDevice,
          pointer,
          UInt32(MemoryLayout<CFString>.size))
      }
      if bindStatus != noErr {
        FlashLog.warn(
          "[dictation] device_bind_failed uid=\(device.uid) status=\(bindStatus) "
            + "falling_back=system_default")
      }
    }

    let bufferByteSize = Self.framesPerBuffer * UInt32(Self.bytesPerSample)
    for _ in 0..<Self.bufferCount {
      var buffer: AudioQueueBufferRef?
      let allocStatus = AudioQueueAllocateBuffer(audioQueue, bufferByteSize, &buffer)
      guard allocStatus == noErr, let allocated = buffer else {
        throw DictationAudioCaptureError.engineStartFailed(
          "CoreAudio AudioQueueAllocateBuffer status \(allocStatus)")
      }
      let enqueueStatus = AudioQueueEnqueueBuffer(audioQueue, allocated, 0, nil)
      guard enqueueStatus == noErr else {
        throw DictationAudioCaptureError.engineStartFailed(
          "CoreAudio AudioQueueEnqueueBuffer status \(enqueueStatus)")
      }
    }

    let startStatus = AudioQueueStart(audioQueue, nil)
    guard startStatus == noErr else {
      throw DictationAudioCaptureError.engineStartFailed(
        "CoreAudio AudioQueueStart status \(startStatus)")
    }

    committed = true
    let active = ActiveQueue(queue: audioQueue, running: runningFlag)
    lock.withLock { $0 = active }
  }

  func stop() {
    // Flip `running = false` synchronously so zero samples arrive after stop(),
    // then tear down the hardware queue asynchronously so main never blocks on
    // CoreAudio IPC.
    disposeActiveQueue(synchronously: false)
  }

  deinit {
    disposeActiveQueue(synchronously: false)
  }

  private func disposeActiveQueue(synchronously: Bool) {
    let active = lock.withLock { current -> ActiveQueue? in
      let existing = current
      current = nil
      return existing
    }
    guard let active else { return }
    active.running.withLock { $0 = false }
    let cleanup: @Sendable () -> Void = {
      AudioQueueStop(active.queue, true)
      AudioQueueDispose(active.queue, true)
    }
    if synchronously {
      cleanup()
    } else {
      teardownQueue.async(execute: cleanup)
    }
  }
}

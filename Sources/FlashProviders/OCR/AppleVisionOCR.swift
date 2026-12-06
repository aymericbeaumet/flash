import CoreGraphics
import CoreML
import CoreMedia
import CoreVideo
import FlashCore
import Foundation
import ScreenCaptureKit
import Vision

/// 100%-local Apple Vision `OCRProvider` backed by zero-copy `SCScreenshotManager`
/// `IOSurface` capture and Apple Neural Engine compute-device pinning on
/// macOS 14+. Captured pixel buffers live strictly in local scope and are never
/// persisted, logged, or transmitted.
public final class AppleVisionOCR: OCRProvider, Sendable {
  public let id: String = "apple_vision"
  public let locality: ExecutionLocality = .local

  private let permissionCheck: @Sendable () -> Bool

  public init(
    permissionCheck: @escaping @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() }
  ) {
    self.permissionCheck = permissionCheck
  }

  public func healthCheck() async -> ProviderHealth {
    guard #available(macOS 14.0, *) else {
      return ProviderHealth(
        available: false,
        locality: .local,
        detail: "Apple Vision OCR requires macOS 14.0 or later.")
    }
    guard permissionCheck() else {
      return ProviderHealth(
        available: false,
        locality: .local,
        detail: "Screen Recording permission is not granted.")
    }
    return ProviderHealth(
      available: true,
      locality: .local,
      detail: "Apple Vision OCR ready.")
  }

  public func recognize(
    region: OCRCaptureRegion,
    options: OCROptions
  ) async throws -> [OCRTextSpan] {
    guard #available(macOS 14.0, *) else { return [] }
    return try await recognizeMacOS14(region: region, options: options)
  }

  /// Computes retina-scaled capture pixel dimensions clamped to
  /// `maxDimension` while preserving aspect ratio.
  public static func capturePixelSize(
    windowSize: CGSize,
    displayScale: CGFloat,
    maxDimension: Int
  ) -> (width: Int, height: Int) {
    guard windowSize.width.isFinite, windowSize.height.isFinite,
      windowSize.width > 0, windowSize.height > 0
    else {
      return (0, 0)
    }
    let scale = (displayScale.isFinite && displayScale > 0) ? displayScale : 2.0
    var pixelWidth = windowSize.width * scale
    var pixelHeight = windowSize.height * scale
    let cap = CGFloat(max(64, maxDimension))
    let longest = max(pixelWidth, pixelHeight)
    if longest > cap {
      let ratio = cap / longest
      pixelWidth *= ratio
      pixelHeight *= ratio
    }
    return (max(1, Int(pixelWidth.rounded())), max(1, Int(pixelHeight.rounded())))
  }

  @available(macOS 14.0, *)
  static func makeTextRequest(
    region: OCRCaptureRegion,
    options: OCROptions
  ) -> VNRecognizeTextRequest {
    let request = VNRecognizeTextRequest()
    request.revision = VNRecognizeTextRequestRevision3
    request.recognitionLevel = options.recognitionLevel == .fast ? .fast : .accurate
    request.usesLanguageCorrection = options.usesLanguageCorrection
    request.automaticallyDetectsLanguage = !options.languages.isEmpty
    if !options.languages.isEmpty {
      request.recognitionLanguages = options.languages
    }
    request.minimumTextHeight = max(0, min(1, options.minimumTextHeight))
    request.regionOfInterest = clampedNormalizedRect(region.cropRectNormalized)
    selectNeuralEngineIfAvailable(for: request)
    return request
  }

  @available(macOS 14.0, *)
  private static func selectNeuralEngineIfAvailable(for request: VNRecognizeTextRequest) {
    guard let devices = (try? request.supportedComputeStageDevices)?[.main] else { return }
    if let neuralEngine = devices.first(where: { device in
      if case .neuralEngine = device { return true }
      return false
    }) {
      request.setComputeDevice(neuralEngine, for: .main)
    }
  }

  private static func clampedNormalizedRect(_ rect: CGRect) -> CGRect {
    let full = CGRect(x: 0, y: 0, width: 1, height: 1)
    guard !rect.isNull, !rect.isInfinite,
      rect.minX.isFinite, rect.minY.isFinite,
      rect.maxX.isFinite, rect.maxY.isFinite
    else {
      return full
    }
    let minX = max(0, min(1, rect.minX))
    let minY = max(0, min(1, rect.minY))
    let maxX = max(minX, min(1, rect.maxX))
    let maxY = max(minY, min(1, rect.maxY))
    let width = maxX - minX
    let height = maxY - minY
    guard width > 0, height > 0 else { return full }
    return CGRect(x: minX, y: minY, width: width, height: height)
  }

  @available(macOS 14.0, *)
  private func recognizeMacOS14(
    region: OCRCaptureRegion,
    options: OCROptions
  ) async throws -> [OCRTextSpan] {
    try Task.checkCancellation()
    guard region.windowNumber != kCGNullWindowID,
      region.windowFrame.width > 0, region.windowFrame.height > 0
    else {
      return []
    }

    let content = try await SCShareableContent.excludingDesktopWindows(
      true, onScreenWindowsOnly: true)
    try Task.checkCancellation()

    guard let scWindow = content.windows.first(where: { $0.windowID == region.windowNumber })
    else {
      return []
    }

    let pixelSize = Self.capturePixelSize(
      windowSize: region.windowFrame.size,
      displayScale: region.displayScale,
      maxDimension: options.maxCaptureDimension)
    guard pixelSize.width > 0, pixelSize.height > 0 else { return [] }

    let configuration = SCStreamConfiguration()
    configuration.showsCursor = false
    configuration.pixelFormat = kCVPixelFormatType_32BGRA
    configuration.scalesToFit = true
    configuration.width = pixelSize.width
    configuration.height = pixelSize.height

    let filter = SCContentFilter(desktopIndependentWindow: scWindow)
    let sampleBuffer = try await SCScreenshotManager.captureSampleBuffer(
      contentFilter: filter, configuration: configuration)
    try Task.checkCancellation()

    if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
      return try autoreleasepool {
        try performRecognition(
          handler: VNImageRequestHandler(
            cvPixelBuffer: pixelBuffer, orientation: .up, options: [:]),
          region: region,
          options: options)
      }
    }

    let cgImage = try await SCScreenshotManager.captureImage(
      contentFilter: filter, configuration: configuration)
    try Task.checkCancellation()

    return try autoreleasepool {
      try performRecognition(
        handler: VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:]),
        region: region,
        options: options)
    }
  }

  @available(macOS 14.0, *)
  private func performRecognition(
    handler: VNImageRequestHandler,
    region: OCRCaptureRegion,
    options: OCROptions
  ) throws -> [OCRTextSpan] {
    try Task.checkCancellation()
    let request = Self.makeTextRequest(region: region, options: options)
    try handler.perform([request])
    try Task.checkCancellation()

    let observations = request.results ?? []
    var spans: [OCRTextSpan] = []
    spans.reserveCapacity(observations.count)

    for observation in observations {
      guard let candidate = observation.topCandidates(1).first else { continue }
      let rawString = candidate.string
      let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }

      let box = observation.boundingBox
      guard box.width > 0, box.height > 0,
        box.minX.isFinite, box.minY.isFinite,
        box.maxX.isFinite, box.maxY.isFinite
      else { continue }

      let matches = OCRLinkExtractor.extract(from: rawString)
      var subSpans: [OCRSubSpan] = []
      subSpans.reserveCapacity(matches.count)
      for match in matches {
        let subRect: CGRect
        if let rectObs = try? candidate.boundingBox(for: match.range) {
          let rect = rectObs.boundingBox
          if rect.width > 0, rect.height > 0,
            rect.minX.isFinite, rect.minY.isFinite,
            rect.maxX.isFinite, rect.maxY.isFinite
          {
            subRect = rect
          } else {
            subRect = OCRTargetBuilder.interpolatedSubRect(
              for: match.range, in: rawString, spanRect: box)
          }
        } else {
          subRect = OCRTargetBuilder.interpolatedSubRect(
            for: match.range, in: rawString, spanRect: box)
        }
        subSpans.append(
          OCRSubSpan(text: match.text, url: match.url, normalizedRect: subRect))
      }

      spans.append(
        OCRTextSpan(
          text: trimmed,
          normalizedRect: box,
          confidence: candidate.confidence,
          subSpans: subSpans))
    }

    return spans
  }
}

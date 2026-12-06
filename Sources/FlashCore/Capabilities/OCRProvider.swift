import CoreGraphics
import Foundation

/// Quality vs. latency trade-off for text recognition.
public enum OCRRecognitionLevel: String, Codable, Sendable, Equatable, CaseIterable {
  case fast
  case accurate
}

/// Configuration passed to an `OCRProvider` for one recognition pass.
public struct OCROptions: Equatable, Sendable {
  public var recognitionLevel: OCRRecognitionLevel
  public var languages: [String]
  public var usesLanguageCorrection: Bool
  public var minimumTextHeight: Float
  public var maxCaptureDimension: Int

  public init(
    recognitionLevel: OCRRecognitionLevel = .accurate,
    languages: [String] = [],
    usesLanguageCorrection: Bool = false,
    minimumTextHeight: Float = 0.008,
    maxCaptureDimension: Int = 2048
  ) {
    self.recognitionLevel = recognitionLevel
    self.languages = languages
    self.usesLanguageCorrection = usesLanguageCorrection
    self.minimumTextHeight = minimumTextHeight
    self.maxCaptureDimension = maxCaptureDimension
  }
}

/// Target window and Vision-normalized region of interest for one OCR pass.
public struct OCRCaptureRegion: Equatable, Sendable {
  public var windowNumber: CGWindowID
  /// Target window frame in global NSScreen bottom-left coordinates.
  public var windowFrame: CGRect
  /// Region of interest inside `windowFrame` in Vision normalized bottom-left
  /// coordinates `[0, 1] x [0, 1]`, allowing the recognizer to skip occluded or
  /// non-content bands.
  public var cropRectNormalized: CGRect
  public var displayScale: CGFloat

  public init(
    windowNumber: CGWindowID,
    windowFrame: CGRect,
    cropRectNormalized: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
    displayScale: CGFloat = 2.0
  ) {
    self.windowNumber = windowNumber
    self.windowFrame = windowFrame
    self.cropRectNormalized = cropRectNormalized
    self.displayScale = displayScale
  }

  /// Computes the tightest Vision-normalized `[0, 1] x [0, 1]` bounding box
  /// covering the portion of `windowFrame` exposed by `visibleRegions`.
  public static func cropRectNormalized(
    windowFrame: CGRect,
    visibleRegions: [CGRect]
  ) -> CGRect {
    let full = CGRect(x: 0, y: 0, width: 1, height: 1)
    guard !windowFrame.isNull, !windowFrame.isInfinite,
      windowFrame.width > 0, windowFrame.height > 0,
      windowFrame.minX.isFinite, windowFrame.minY.isFinite,
      windowFrame.maxX.isFinite, windowFrame.maxY.isFinite,
      !visibleRegions.isEmpty
    else {
      return full
    }

    var union = CGRect.null
    for region in visibleRegions {
      guard !region.isNull, !region.isInfinite, !region.isEmpty else { continue }
      let intersection = region.intersection(windowFrame)
      guard !intersection.isNull, !intersection.isEmpty else { continue }
      union = union.union(intersection)
    }

    guard !union.isNull, !union.isEmpty else { return full }
    let minX = max(0, min(1, (union.minX - windowFrame.minX) / windowFrame.width))
    let minY = max(0, min(1, (union.minY - windowFrame.minY) / windowFrame.height))
    let maxX = max(minX, min(1, (union.maxX - windowFrame.minX) / windowFrame.width))
    let maxY = max(minY, min(1, (union.maxY - windowFrame.minY) / windowFrame.height))
    let width = maxX - minX
    let height = maxY - minY
    guard width > 0, height > 0 else { return full }
    return CGRect(x: minX, y: minY, width: width, height: height)
  }
}

/// Exact sub-range geometry for an embedded link or path within a recognized
/// text line, expressed in full-frame Vision normalized bottom-left coordinates.
public struct OCRSubSpan: Equatable, Sendable {
  public var text: String
  public var url: String?
  public var normalizedRect: CGRect

  public init(text: String, url: String? = nil, normalizedRect: CGRect) {
    self.text = text
    self.url = url
    self.normalizedRect = normalizedRect
  }
}

/// One recognized text line from an `OCRProvider`, expressed in full-frame
/// Vision normalized bottom-left coordinates `[0, 1] x [0, 1]`.
public struct OCRTextSpan: Equatable, Sendable {
  public var text: String
  public var normalizedRect: CGRect
  public var confidence: Float
  public var subSpans: [OCRSubSpan]

  public init(
    text: String,
    normalizedRect: CGRect,
    confidence: Float = 1.0,
    subSpans: [OCRSubSpan] = []
  ) {
    self.text = text
    self.normalizedRect = normalizedRect
    self.confidence = confidence
    self.subSpans = subSpans
  }
}

/// Pluggable optical character recognition capability provider.
public protocol OCRProvider: CapabilityProvider {
  func recognize(region: OCRCaptureRegion, options: OCROptions) async throws -> [OCRTextSpan]
}

extension OCRProvider {
  public var capabilities: Set<ProviderCapability> { [.ocr] }
}

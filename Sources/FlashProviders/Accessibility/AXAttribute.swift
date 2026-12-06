import ApplicationServices
import FlashCore
import Foundation

/// Batched attribute values of one AX element, read in place without bridging
/// the returned `CFArray` into `[Any]`. Shared across `AccessibilityProvider`,
/// `AccessibilityReadiness`, and `BigramTextCollector`.
struct AXBatchValues {
  private static let axValueTypeID: CFTypeID = AXValueGetTypeID()
  private static let axElementTypeID: CFTypeID = AXUIElementGetTypeID()
  private let array: CFArray

  init?(_ array: CFArray?, expectedCount: Int) {
    guard let array, CFArrayGetCount(array) == expectedCount else { return nil }
    self.array = array
  }

  /// One batched `AXUIElementCopyMultipleAttributeValues` IPC.
  static func read(
    _ element: AXUIElement, attributes: CFArray, expectedCount: Int
  ) -> AXBatchValues? {
    var raw: CFArray?
    guard
      AXUIElementCopyMultipleAttributeValues(
        element, attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success
    else { return nil }
    return AXBatchValues(raw, expectedCount: expectedCount)
  }

  @inline(__always)
  private func ref(_ index: Int) -> CFTypeRef? {
    guard let pointer = CFArrayGetValueAtIndex(array, index) else { return nil }
    return Unmanaged<CFTypeRef>.fromOpaque(pointer).takeUnretainedValue()
  }

  func string(_ index: Int) -> String? {
    guard let value = ref(index), CFGetTypeID(value) == CFStringGetTypeID() else {
      return nil
    }
    return (value as! CFString) as String
  }

  /// Raw string or `NSAttributedString`'s underlying text (preserves whitespace
  /// so UTF-16 indexes match `kAXBoundsForRangeParameterizedAttribute`).
  func textString(_ index: Int) -> String? {
    guard let value = ref(index) else { return nil }
    let typeID = CFGetTypeID(value)
    if typeID == CFStringGetTypeID() {
      return (value as! CFString) as String
    }
    if typeID == CFAttributedStringGetTypeID() {
      return (value as! NSAttributedString).string
    }
    return nil
  }

  /// `string` trimmed of surrounding whitespace, `nil` when nothing remains.
  func trimmedString(_ index: Int) -> String? {
    guard let value = string(index) else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  func numberString(_ index: Int) -> String? {
    guard let value = ref(index), CFGetTypeID(value) == CFNumberGetTypeID() else {
      return nil
    }
    return (value as! NSNumber).stringValue
  }

  func windowNumber(_ index: Int) -> CGWindowID? {
    guard let value = ref(index), CFGetTypeID(value) == CFNumberGetTypeID() else {
      return nil
    }
    var raw: Int64 = 0
    guard CFNumberGetValue(unsafeBitCast(value, to: CFNumber.self), .sInt64Type, &raw),
      raw > 0, let id = CGWindowID(exactly: raw)
    else { return nil }
    return id
  }

  func bool(_ index: Int) -> Bool? {
    guard let value = ref(index) else { return nil }
    let typeID = CFGetTypeID(value)
    if typeID == CFBooleanGetTypeID() {
      return CFBooleanGetValue((value as! CFBoolean))
    }
    if typeID == CFNumberGetTypeID() {
      return (value as! NSNumber).boolValue
    }
    return nil
  }

  func axValue(_ index: Int) -> AXValue? {
    guard let value = ref(index), CFGetTypeID(value) == Self.axValueTypeID else { return nil }
    return (value as! AXValue)
  }

  /// Error placeholder stored in this slot when the attribute failed or is
  /// unsupported; nil when the slot holds a real value.
  func axError(_ index: Int) -> AXError? {
    guard let value = axValue(index), AXValueGetType(value) == .axError else { return nil }
    var code = AXError.success
    guard AXValueGetValue(value, .axError, &code) else { return nil }
    return code
  }

  func element(_ index: Int) -> AXUIElement? {
    guard let value = ref(index), CFGetTypeID(value) == Self.axElementTypeID else { return nil }
    return (value as! AXUIElement)
  }

  func elements(_ index: Int) -> [AXUIElement]? {
    guard let value = ref(index), CFGetTypeID(value) == CFArrayGetTypeID() else {
      return nil
    }
    return (value as! CFArray) as? [AXUIElement]
  }

  /// A URL attribute as its absolute string, or the trimmed string the
  /// attribute holds instead.
  func url(_ index: Int) -> String? {
    guard let value = ref(index) else { return nil }
    if CFGetTypeID(value) == CFURLGetTypeID() {
      return ((value as! CFURL) as URL).absoluteString
    }
    return trimmedString(index)
  }

  func frame(posIndex: Int, sizeIndex: Int, screenH: CGFloat) -> CGRect? {
    guard let pos = axValue(posIndex), let size = axValue(sizeIndex) else { return nil }
    return AccessibilityProvider.frameFromAX(pos: pos, size: size, screenH: screenH)
  }
}

/// Typed AX attribute accessors shared across the codebase.
///
/// Before extraction this set of helpers was duplicated between
/// `AccessibilityProvider` (FlashProviders) and `NormalModeDispatcher`
/// (the app target), with subtle differences in the URL handler. The
/// duplicates have been collapsed onto this namespace; both modules
/// call into here.
public enum AXAttribute {
  public static func role(_ element: AXUIElement) -> String? {
    string(element, kAXRoleAttribute as String)
  }

  public static func children(_ element: AXUIElement) -> [AXUIElement] {
    var raw: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &raw)
        == .success,
      let children = raw as? [AXUIElement]
    else { return [] }
    return children
  }

  public static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
      let value = raw,
      CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    return (value as! AXUIElement)
  }

  public static func string(_ element: AXUIElement, _ name: String) -> String? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
      let value = raw
    else { return nil }
    return value as? String
  }

  public static func bool(_ element: AXUIElement, _ name: String) -> Bool? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
      let value = raw
    else { return nil }
    return value as? Bool
  }

  public static func url(_ element: AXUIElement, _ name: String) -> String? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
      let value = raw
    else { return nil }
    if let url = value as? URL { return url.absoluteString }
    if CFGetTypeID(value) == CFURLGetTypeID() {
      return (value as! URL).absoluteString
    }
    return value as? String
  }

  public static func number(_ element: AXUIElement, _ name: String) -> Double? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
      let value = raw
    else { return nil }
    if CFGetTypeID(value) == CFNumberGetTypeID() {
      return (value as! NSNumber).doubleValue
    }
    if let number = value as? NSNumber {
      return number.doubleValue
    }
    return nil
  }

  public static func point(_ element: AXUIElement, _ name: String) -> CGPoint? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
      let value = raw,
      CFGetTypeID(value) == AXValueGetTypeID()
    else { return nil }
    let axValue = value as! AXValue
    guard AXValueGetType(axValue) == .cgPoint else { return nil }
    var point = CGPoint.zero
    guard AXValueGetValue(axValue, .cgPoint, &point) else { return nil }
    return point
  }

  public static func size(_ element: AXUIElement, _ name: String) -> CGSize? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
      let value = raw,
      CFGetTypeID(value) == AXValueGetTypeID()
    else { return nil }
    let axValue = value as! AXValue
    guard AXValueGetType(axValue) == .cgSize else { return nil }
    var size = CGSize.zero
    guard AXValueGetValue(axValue, .cgSize, &size) else { return nil }
    return size
  }

  /// Screen rect of a character range within a text-bearing element, via the
  /// parameterized `kAXBoundsForRangeParameterizedAttribute`. Returned in
  /// NSScreen bottom-left coordinates (flipped by `screenH`, matching
  /// `frameFromAX`). nil if the element doesn't support it or the range is
  /// empty. Used to find a point guaranteed to sit on a multi-line link/text
  /// element (e.g. its first character) so a synthesized click never lands in
  /// the empty inter-line gap of the element's union bounding box.
  public static func boundsForRange(
    _ element: AXUIElement, location: Int, length: Int, screenH: CGFloat
  ) -> CGRect? {
    var range = CFRange(location: location, length: length)
    guard let rangeValue = AXValueCreate(.cfRange, &range) else { return nil }
    var raw: CFTypeRef?
    guard
      AXUIElementCopyParameterizedAttributeValue(
        element,
        kAXBoundsForRangeParameterizedAttribute as CFString,
        rangeValue,
        &raw) == .success,
      let value = raw,
      CFGetTypeID(value) == AXValueGetTypeID()
    else { return nil }
    let axValue = value as! AXValue
    guard AXValueGetType(axValue) == .cgRect else { return nil }
    var rect = CGRect.zero
    guard AXValueGetValue(axValue, .cgRect, &rect), rect.width > 0, rect.height > 0
    else { return nil }
    return ScreenRect<AXSpace>(rect).toNS(primaryHeight: screenH).cgRect
  }

  /// The substring for UTF-16 `range`, via `kAXStringForRangeParameterizedAttribute`.
  public static func stringForRange(
    _ element: AXUIElement, location: Int, length: Int
  ) -> String? {
    guard location >= 0, length > 0 else { return nil }
    var range = CFRange(location: location, length: length)
    guard let rangeValue = AXValueCreate(.cfRange, &range) else { return nil }
    var raw: CFTypeRef?
    guard
      AXUIElementCopyParameterizedAttributeValue(
        element,
        kAXStringForRangeParameterizedAttribute as CFString,
        rangeValue,
        &raw) == .success,
      let value = raw
    else { return nil }
    let typeID = CFGetTypeID(value)
    if typeID == CFStringGetTypeID() {
      return (value as! CFString) as String
    }
    if typeID == CFAttributedStringGetTypeID() {
      return (value as! NSAttributedString).string
    }
    return value as? String
  }

  /// The on-screen character range, when the element publishes one. A range
  /// that covers the whole value is the document, not the window.
  public static func visibleCharacterRange(_ element: AXUIElement) -> CFRange? {
    storedRange(element, kAXVisibleCharacterRangeAttribute as String)
  }

  /// The UTF-16 range of visual line `line`. Nil when the element has no
  /// line layout, or `line` is past the last line.
  public static func rangeForLine(_ element: AXUIElement, line: Int) -> CFRange? {
    guard line >= 0 else { return nil }
    let parameter = NSNumber(value: line)
    var raw: CFTypeRef?
    guard
      AXUIElementCopyParameterizedAttributeValue(
        element, kAXRangeForLineParameterizedAttribute as CFString, parameter, &raw) == .success,
      let raw
    else { return nil }
    return range(from: raw)
  }

  /// The visual line that contains UTF-16 index `index`.
  public static func lineForIndex(_ element: AXUIElement, index: Int) -> Int? {
    guard index >= 0 else { return nil }
    let parameter = NSNumber(value: index)
    var raw: CFTypeRef?
    guard
      AXUIElementCopyParameterizedAttributeValue(
        element, kAXLineForIndexParameterizedAttribute as CFString, parameter, &raw) == .success,
      let raw
    else { return nil }
    if let number = raw as? NSNumber { return number.intValue }
    guard CFGetTypeID(raw) == CFNumberGetTypeID() else { return nil }
    return (raw as! NSNumber).intValue
  }

  private static func storedRange(_ element: AXUIElement, _ name: String) -> CFRange? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success, let raw
    else { return nil }
    return range(from: raw)
  }

  private static func range(from raw: CFTypeRef) -> CFRange? {
    guard CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    let value = raw as! AXValue
    guard AXValueGetType(value) == .cfRange else { return nil }
    var range = CFRange()
    guard AXValueGetValue(value, .cfRange, &range), range.location >= 0, range.length > 0
    else { return nil }
    return range
  }
}

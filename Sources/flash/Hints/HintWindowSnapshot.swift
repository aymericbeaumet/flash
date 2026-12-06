import CoreGraphics
import FlashCore

struct HintWindowSnapshot: Equatable, Sendable {
  let number: CGWindowID
  let layer: Int
  let frame: CGRect

  static func current(
    pid: pid_t, primaryHeight: CGFloat, windowNumber: CGWindowID? = nil
  ) -> Self? {
    guard let entries = WindowSnapshot.readEntries(primaryH: primaryHeight) else { return nil }
    return resolve(entries, pid: pid, windowNumber: windowNumber)
  }

  static func resolve(
    _ entries: [WindowSnapshot.Entry], pid: pid_t, windowNumber: CGWindowID? = nil
  ) -> Self? {
    if let windowNumber {
      guard
        let matched = entries.first(where: {
          $0.pid == pid && $0.windowNumber == windowNumber
            && $0.nsBounds.width > 0 && $0.nsBounds.height > 0
        })
      else { return nil }
      return Self(number: matched.windowNumber, layer: matched.layer, frame: matched.nsBounds)
    }
    let layerZero = entries.filter { $0.pid == pid && $0.layer == 0 }.map(\.nsBounds)
    guard
      let active = entries.first(where: {
        $0.pid == pid && $0.windowNumber > 0
          && WindowSnapshot.isInteractionSurfaceLayer($0.layer)
          && !($0.layer == 0
            && WindowSnapshot.isAnchoredCard($0.nsBounds, amongLayer0App: layerZero))
          && $0.nsBounds.width > 0 && $0.nsBounds.height > 0
      })
    else { return nil }
    return Self(number: active.windowNumber, layer: active.layer, frame: active.nsBounds)
  }
}

import Foundation

/// A fixed-capacity buffer that drops its oldest element when full.
struct TelemetryRing<Element> {
  private var storage: [Element] = []
  private var head = 0
  private(set) var capacity: Int

  init(capacity: Int) {
    self.capacity = max(0, capacity)
  }

  var count: Int { storage.count }

  /// Oldest first.
  var elements: [Element] {
    Array(storage[head...]) + Array(storage[..<head])
  }

  mutating func append(_ element: Element) {
    guard capacity > 0 else { return }
    if storage.count < capacity {
      storage.append(element)
    } else {
      storage[head] = element
      head = (head + 1) % capacity
    }
  }

  mutating func resize(_ next: Int) {
    let kept = Array(elements.suffix(max(0, next)))
    capacity = max(0, next)
    storage = kept
    head = 0
  }

  mutating func removeAll() {
    storage.removeAll()
    head = 0
  }
}

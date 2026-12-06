import Foundation

/// One connection's unsent frames, bounded, pure. Replies (`welcome`,
/// `result`, `subscribed`, `error`) are always admitted: the in-flight cap
/// bounds them. Events are admitted under `maxEvents` frames and
/// `maxEventBytes` bytes. A replacement event (`HostEvent.supersedesEarlier`,
/// keyed by `PluginProtocol.coalescingKey`) first drops an unsent one with
/// its key and joins the tail, as a plugin's queue does, so a slow reader
/// sees the latest state; an event that still does not fit overflows the
/// subscriber, which the server then disconnects. The frame being written
/// is never dropped or coalesced away: that would cut a line in half.
///
/// Consumes from the front via a head offset and tombstones coalesced slots
/// in O(1), compacting storage only when empty or when
/// `head >= compactionThreshold && head * 2 >= storage.count`.
struct IPCOutbox {
  static let compactionThreshold = 4096

  enum Admission: Equatable {
    case queued
    /// An older unsent event with the same key was dropped for this one.
    case coalesced
    /// It does not fit: the subscriber is too far behind.
    case overflow
  }

  private struct Frame {
    var data: Data
    var isEvent: Bool
    var coalescingKey: String?
  }

  let maxEvents: Int
  let maxEventBytes: Int
  /// Backing storage; slots before `head` are consumed and tombstoned
  /// coalesced slots are `nil`. Invariant: `head == frames.count || frames[head] != nil`.
  private var frames: [Frame?] = []
  private var head = 0
  private var liveCount = 0
  /// Index in `frames` of the latest unsent event carrying each coalescing key.
  private var coalescingIndex: [String: Int] = [:]
  /// Bytes of `frames[head]` already written.
  private var written = 0
  private(set) var eventCount = 0
  private(set) var eventBytes = 0

  init(
    maxEvents: Int = IPCProtocol.maxQueuedEvents,
    maxEventBytes: Int = IPCProtocol.maxQueuedEventBytes
  ) {
    self.maxEvents = maxEvents
    self.maxEventBytes = maxEventBytes
  }

  var isEmpty: Bool { liveCount == 0 }
  var count: Int { liveCount }
  var headOffset: Int { head }
  var storageCount: Int { frames.count }

  mutating func enqueueReply(_ data: Data) {
    frames.append(Frame(data: data, isEvent: false, coalescingKey: nil))
    liveCount += 1
  }

  mutating func enqueueEvent(_ data: Data, coalescingKey key: String?) -> Admission {
    var admission = Admission.queued
    if let key,
      let index = coalescingIndex[key],
      index >= head, index < frames.count,
      let existing = frames[index],
      !(index == head && written > 0)
    {
      eventCount -= 1
      eventBytes -= existing.data.count
      frames[index] = nil
      liveCount -= 1
      coalescingIndex.removeValue(forKey: key)
      if index == head { advanceHead() }
      admission = .coalesced
    }
    guard eventCount < maxEvents, eventBytes + data.count <= maxEventBytes else {
      return .overflow
    }
    let slot = frames.count
    frames.append(Frame(data: data, isEvent: true, coalescingKey: key))
    liveCount += 1
    eventCount += 1
    eventBytes += data.count
    if let key { coalescingIndex[key] = slot }
    return admission
  }

  /// Drop every unsent frame for `data`, the last thing this connection
  /// says (an `overflow` or `shutting_down` error). A frame already half
  /// written stays ahead of it, so the line it started still ends.
  mutating func replaceWithFinal(_ data: Data) {
    coalescingIndex.removeAll(keepingCapacity: true)
    let finalFrame = Frame(data: data, isEvent: false, coalescingKey: nil)
    if written > 0, head < frames.count, let current = frames[head] {
      frames = [current, finalFrame]
      head = 0
      liveCount = 2
      eventCount = current.isEvent ? 1 : 0
      eventBytes = current.isEvent ? current.data.count : 0
    } else {
      frames = [finalFrame]
      head = 0
      liveCount = 1
      written = 0
      eventCount = 0
      eventBytes = 0
    }
  }

  /// Hand bytes to `write`, which returns how many it took (0 when the
  /// socket is full), until everything is written or it takes nothing.
  /// Returns false when `write` failed (it returned a negative count).
  mutating func drain(_ write: (UnsafeRawBufferPointer) -> Int) -> Bool {
    while head < frames.count {
      guard let frame = frames[head] else {
        head += 1
        continue
      }
      let count = frame.data.withUnsafeBytes { raw in
        write(UnsafeRawBufferPointer(rebasing: raw[written...]))
      }
      if count < 0 { return false }
      if count == 0 {
        compactIfNeeded()
        return true
      }
      written += count
      guard written >= frame.data.count else { continue }
      if frame.isEvent {
        eventCount -= 1
        eventBytes -= frame.data.count
      }
      if let key = frame.coalescingKey, coalescingIndex[key] == head {
        coalescingIndex.removeValue(forKey: key)
      }
      frames[head] = nil
      liveCount -= 1
      head += 1
      written = 0
      advanceHead()
    }
    compactIfNeeded()
    return true
  }

  /// The unsent frames' names, oldest first, for tests: each frame's
  /// coalescing key, or nil.
  var keys: [String?] {
    frames[head...].compactMap { $0 }.map(\.coalescingKey)
  }

  private mutating func advanceHead() {
    while head < frames.count, frames[head] == nil {
      head += 1
    }
    compactIfNeeded()
  }

  private mutating func compactIfNeeded() {
    if head == frames.count {
      if !frames.isEmpty {
        frames.removeAll(keepingCapacity: frames.capacity <= Self.compactionThreshold)
        coalescingIndex.removeAll(keepingCapacity: true)
        head = 0
      }
    } else if head >= Self.compactionThreshold && head * 2 >= frames.count {
      let shift = head
      frames.removeFirst(shift)
      for key in coalescingIndex.keys {
        if let old = coalescingIndex[key] {
          coalescingIndex[key] = old - shift
        }
      }
      head = 0
    }
  }
}

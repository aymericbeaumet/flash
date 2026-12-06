import Foundation

/// Splits a byte stream into newline-delimited frames, each at most
/// `maxFrameBytes` long (the newline excluded). Blank lines are skipped, so a
/// session typed by hand survives an extra Return. Once a frame is too
/// large the stream has no trustworthy boundary left: the reader reports
/// `.tooLarge` once and ignores everything after it.
///
/// Consumes frames by advancing a head offset and compacts storage only when
/// empty or when `head >= compactionThreshold && head * 2 >= buffer.count`.
struct IPCFrameReader {
  static let compactionThreshold = 4096

  enum Output: Equatable {
    case frame(Data)
    case tooLarge
  }

  let maxFrameBytes: Int
  private var buffer = Data()
  /// Byte offset in `buffer` where the next unconsumed frame begins.
  private var head = 0
  /// Bytes past `head` already searched for a newline.
  private var scanned = 0
  private(set) var poisoned = false

  var headOffset: Int { head }
  var bufferedBytes: Int { buffer.count }

  init(maxFrameBytes: Int) {
    self.maxFrameBytes = maxFrameBytes
  }

  /// The frames `bytes` completes, in order.
  mutating func append(_ bytes: Data) -> [Output] {
    guard !poisoned else { return [] }
    if !bytes.isEmpty { buffer.append(bytes) }
    var outputs: [Output] = []
    while true {
      let base = buffer.startIndex
      let frameStart = base + head
      let scanStart = frameStart + scanned
      guard let newline = buffer[scanStart...].firstIndex(of: 0x0A) else {
        let unconsumed = buffer.endIndex - frameStart
        scanned = unconsumed
        if unconsumed > maxFrameBytes { return outputs + [poison()] }
        compactIfNeeded()
        return outputs
      }
      let line = buffer[frameStart..<newline]
      if line.count > maxFrameBytes { return outputs + [poison()] }
      let isBlank = line.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
      if !isBlank { outputs.append(.frame(Data(line))) }
      head = (newline - base) + 1
      scanned = 0
    }
  }

  private mutating func compactIfNeeded() {
    let remaining = buffer.count - head
    if remaining == 0 {
      if !buffer.isEmpty {
        buffer.removeAll(keepingCapacity: buffer.count <= Self.compactionThreshold)
        head = 0
      }
    } else if head >= Self.compactionThreshold && head * 2 >= buffer.count {
      let base = buffer.startIndex
      buffer.removeSubrange(base..<(base + head))
      head = 0
    }
  }

  private mutating func poison() -> Output {
    poisoned = true
    buffer = Data()
    head = 0
    scanned = 0
    return .tooLarge
  }
}

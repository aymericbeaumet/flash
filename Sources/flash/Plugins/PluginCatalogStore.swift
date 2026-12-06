import FlashCore
import Foundation

/// Host-owned warm-catalog store fed by plugin `state.set` (`catalog:<source>`)
/// and `state.patch` (`catalog:<source>`) frames.
///
/// First paint of the flashlight reads host memory directly and never blocks
/// on a plugin. Full publishes prepare rows off the lock; O(k) delta patches
/// prepare ONLY the upserted items (`catalogPrepareQueue`) and apply in-place
/// index updates by `Item.id`. Per-plugin drop epochs prevent a concurrent
/// `publish`/`patch` from resurrecting rows after `drop(pluginID:)` or
/// `removeAll()`.
final class PluginCatalogStore: @unchecked Sendable {
  /// Dedicated background queue for off-queue `CandidateFinder.prepare` work
  /// so neither `PluginProcess` nor `PluginSocketTransport.sharedIOQueue`
  /// stalls on catalog preparation.
  static let prepareQueue = DispatchQueue(label: "flash.plugin.catalog.prepare", qos: .utility)

  struct Entry {
    var rows: [Candidate]
    var generation: UInt64
    var publishedAt: Date
    /// The merged catalog's wire bytes (`quotas.catalog_bytes`).
    var encodedBytes: Int
  }

  enum PublishOutcome: Equatable {
    case stored
    /// The rows it names are already held: nothing moved.
    case unchanged
    /// The merged catalog would exceed the row or byte quota: nothing moved.
    case overQuota
    /// The plugin was dropped or the store was cleared while this write was
    /// in flight; rows were discarded rather than resurrected.
    case dropped
  }

  private struct SourceRows {
    var rows: [Candidate]
    var ids: [String]
    var rowBytes: [Int]
    var spanBytes: Int
    var indexByID: [String: Int]

    init(rows: [Candidate], rowBytes: [Int]) {
      self.rows = rows
      self.rowBytes = rowBytes
      self.spanBytes = rowBytes.reduce(0, +)
      var ids: [String] = []
      var indexByID: [String: Int] = [:]
      ids.reserveCapacity(rows.count)
      indexByID.reserveCapacity(rows.count)
      for (index, row) in rows.enumerated() {
        let id = row.metadata[CandidateMetadataKey.itemID] ?? ""
        ids.append(id)
        if !id.isEmpty {
          indexByID[id] = index
        }
      }
      self.ids = ids
      self.indexByID = indexByID
    }
  }

  private struct Catalog {
    /// Sources in first-publication order; the merged rows follow it.
    var order: [String] = []
    var sources: [String: SourceRows] = [:]
    var entry: Entry

    var mergedRows: [Candidate] { order.flatMap { sources[$0]?.rows ?? [] } }
    var rowCount: Int { sources.values.reduce(0) { $0 + $1.rows.count } }
    var encodedBytes: Int {
      PluginWireCodec.DecodedPublish.catalogBytes(
        spanSum: sources.values.reduce(0) { $0 + $1.spanBytes }, rows: rowCount)
    }
  }

  private let lock = NSLock()
  private var catalogs: [String: Catalog] = [:]
  private var generation: UInt64 = 0
  private var dropEpochs: [String: UInt64] = [:]
  private var clearEpoch: UInt64 = 0
  private var lastNotifyAt: Date?
  private var notifyScheduled = false
  /// Minimum spacing of `onCatalogsChanged` callbacks. Overridable so tests
  /// exercise coalescing in milliseconds.
  var notifyInterval: TimeInterval = 1.0
  /// Fired on the main queue, coalesced to at most one call per
  /// `notifyInterval`.
  var onCatalogsChanged: (() -> Void)?
  /// Testability seam invoked right before the final commit lock acquisition
  /// so concurrent `drop` / CAS race tests are deterministic.
  var beforeCommitHook: (() -> Void)?
  private let notifyClientID = "core:catalog_notify:\(UUID().uuidString)"

  /// Publish pre-constructed rows from an in-process native plugin directly
  /// into the store without wire-byte serialization.
  @discardableResult
  func publishNative(pluginID: String, rows: [Candidate], source: String? = nil) -> PublishOutcome {
    publish(
      pluginID: pluginID,
      PluginWireCodec.DecodedPublish(
        source: source,
        rows: rows,
        rowBytes: Array(repeating: 0, count: rows.count)))
  }

  /// Merge one decoded full/source publish into `pluginID`'s catalog.
  @discardableResult
  func publish(pluginID: String, _ publish: PluginWireCodec.DecodedPublish) -> PublishOutcome {
    let (startClear, startDrop) = snapshotEpochs(for: pluginID)
    while true {
      lock.lock()
      guard clearEpoch == startClear, dropEpochs[pluginID, default: 0] == startDrop else {
        lock.unlock()
        return .dropped
      }
      let current = catalogs[pluginID]
      lock.unlock()
      let before = current?.entry.generation

      if let source = publish.source {
        let held = current?.sources[source]?.rows ?? []
        if Self.sameCatalog(held, publish.rows) { return .unchanged }
      }
      guard var next = Self.merged(publish, into: current) else { return .overQuota }
      let mergedRows = next.mergedRows
      if publish.source == nil, let current, Self.sameCatalog(current.entry.rows, mergedRows) {
        return .unchanged
      }
      // Prepare once on changed publish (off-main, outside the lock).
      let preparedRows: [Candidate]
      if let source = publish.source {
        if var updated = next.sources[source], !updated.rows.isEmpty {
          updated.rows = CandidateFinder.prepare(updated.rows)
          next.sources[source] = updated
        }
        preparedRows = next.mergedRows
      } else {
        preparedRows = CandidateFinder.prepare(mergedRows)
        var offset = 0
        for source in next.order {
          guard var group = next.sources[source] else { continue }
          let count = group.rows.count
          group.rows = Array(preparedRows[offset..<(offset + count)])
          next.sources[source] = group
          offset += count
        }
      }

      beforeCommitHook?()
      lock.lock()
      guard clearEpoch == startClear, dropEpochs[pluginID, default: 0] == startDrop else {
        lock.unlock()
        return .dropped
      }
      guard catalogs[pluginID]?.entry.generation == before else {
        lock.unlock()
        continue
      }
      generation &+= 1
      var stored = next
      stored.entry = Entry(
        rows: preparedRows, generation: generation, publishedAt: Date(),
        encodedBytes: next.encodedBytes)
      catalogs[pluginID] = stored
      lock.unlock()
      scheduleNotify()
      return .stored
    }
  }

  /// Apply an O(k) delta patch (`state.patch`) to `source` of `pluginID`.
  /// Prepares ONLY the `upsert` rows off the lock and updates the source's
  /// `indexByID` table in-place without re-preparing untouched items.
  @discardableResult
  func patch(
    pluginID: String,
    source: String,
    upsert: [Candidate],
    upsertBytes: [Int]? = nil,
    remove: [String]
  ) -> PublishOutcome {
    guard !upsert.isEmpty || !remove.isEmpty else { return .unchanged }
    let bytes = upsertBytes ?? Array(repeating: 0, count: upsert.count)
    precondition(bytes.count == upsert.count)
    let (startClear, startDrop) = snapshotEpochs(for: pluginID)
    // Prepare ONLY the k upserted rows once, outside the lock.
    let preparedUpserts = upsert.isEmpty ? [] : CandidateFinder.prepare(upsert)
    let removeSet = Set(remove)

    while true {
      lock.lock()
      guard clearEpoch == startClear, dropEpochs[pluginID, default: 0] == startDrop else {
        lock.unlock()
        return .dropped
      }
      let current = catalogs[pluginID]
      lock.unlock()
      let before = current?.entry.generation

      var next =
        current
        ?? Catalog(entry: Entry(rows: [], generation: 0, publishedAt: Date(), encodedBytes: 2))
      var group = next.sources[source] ?? SourceRows(rows: [], rowBytes: [])
      var changed = false

      if !removeSet.isEmpty, !group.rows.isEmpty {
        let hadMatch = removeSet.contains { group.indexByID[$0] != nil }
        if hadMatch {
          var keptRows: [Candidate] = []
          var keptIDs: [String] = []
          var keptBytes: [Int] = []
          var newIndex: [String: Int] = [:]
          keptRows.reserveCapacity(group.rows.count)
          keptIDs.reserveCapacity(group.rows.count)
          keptBytes.reserveCapacity(group.rows.count)
          newIndex.reserveCapacity(group.rows.count)
          var span = 0
          for i in 0..<group.rows.count {
            let id = group.ids[i]
            if !id.isEmpty, removeSet.contains(id) {
              changed = true
              continue
            }
            let idx = keptRows.count
            keptRows.append(group.rows[i])
            keptIDs.append(id)
            let b = group.rowBytes[i]
            keptBytes.append(b)
            span += b
            if !id.isEmpty { newIndex[id] = idx }
          }
          group.rows = keptRows
          group.ids = keptIDs
          group.rowBytes = keptBytes
          group.spanBytes = span
          group.indexByID = newIndex
        }
      }

      for (candidate, rowByteCount) in zip(preparedUpserts, bytes) {
        let id = candidate.metadata[CandidateMetadataKey.itemID] ?? ""
        if !id.isEmpty, let existingIdx = group.indexByID[id] {
          if !Self.sameCandidate(group.rows[existingIdx], candidate) {
            changed = true
          }
          group.spanBytes += rowByteCount - group.rowBytes[existingIdx]
          group.rows[existingIdx] = candidate
          group.rowBytes[existingIdx] = rowByteCount
        } else {
          let idx = group.rows.count
          group.rows.append(candidate)
          group.ids.append(id)
          group.rowBytes.append(rowByteCount)
          group.spanBytes += rowByteCount
          if !id.isEmpty { group.indexByID[id] = idx }
          changed = true
        }
      }

      if !changed { return .unchanged }

      if group.rows.isEmpty {
        next.sources.removeValue(forKey: source)
        next.order.removeAll { $0 == source }
      } else {
        if next.sources[source] == nil { next.order.append(source) }
        next.sources[source] = group
      }

      guard next.rowCount <= PluginProtocol.maxCatalogRows,
        next.encodedBytes <= PluginProtocol.maxCatalogBytes
      else { return .overQuota }

      let mergedRows = next.mergedRows
      beforeCommitHook?()
      lock.lock()
      guard clearEpoch == startClear, dropEpochs[pluginID, default: 0] == startDrop else {
        lock.unlock()
        return .dropped
      }
      guard catalogs[pluginID]?.entry.generation == before else {
        lock.unlock()
        continue
      }
      generation &+= 1
      var stored = next
      stored.entry = Entry(
        rows: mergedRows, generation: generation, publishedAt: Date(),
        encodedBytes: next.encodedBytes)
      catalogs[pluginID] = stored
      lock.unlock()
      scheduleNotify()
      return .stored
    }
  }

  @discardableResult
  func patch(pluginID: String, _ decoded: PluginWireCodec.DecodedPatch) -> PublishOutcome {
    patch(
      pluginID: pluginID,
      source: decoded.source,
      upsert: decoded.upsert,
      upsertBytes: decoded.upsertBytes,
      remove: decoded.remove)
  }

  private func snapshotEpochs(for pluginID: String) -> (clear: UInt64, drop: UInt64) {
    lock.lock()
    defer { lock.unlock() }
    return (clearEpoch, dropEpochs[pluginID, default: 0])
  }

  private static func merged(
    _ publish: PluginWireCodec.DecodedPublish, into current: Catalog?
  ) -> Catalog? {
    var next =
      current
      ?? Catalog(entry: Entry(rows: [], generation: 0, publishedAt: Date(), encodedBytes: 2))
    if let source = publish.source {
      if publish.rows.isEmpty {
        next.sources.removeValue(forKey: source)
        next.order.removeAll { $0 == source }
      } else {
        if next.sources[source] == nil { next.order.append(source) }
        next.sources[source] = SourceRows(rows: publish.rows, rowBytes: publish.rowBytes)
      }
    } else {
      next.order = []
      next.sources = [:]
      var groupedRows: [String: [Candidate]] = [:]
      var groupedBytes: [String: [Int]] = [:]
      for (row, bytes) in zip(publish.rows, publish.rowBytes) {
        let source = row.metadata[CandidateMetadataKey.source] ?? ""
        if groupedRows[source] == nil {
          next.order.append(source)
        }
        groupedRows[source, default: []].append(row)
        groupedBytes[source, default: []].append(bytes)
      }
      for source in next.order {
        next.sources[source] = SourceRows(
          rows: groupedRows[source] ?? [], rowBytes: groupedBytes[source] ?? [])
      }
    }
    guard next.rowCount <= PluginProtocol.maxCatalogRows,
      next.encodedBytes <= PluginProtocol.maxCatalogBytes
    else { return nil }
    return next
  }

  private static func sameCandidate(_ left: Candidate, _ right: Candidate) -> Bool {
    left.title == right.title
      && left.url == right.url
      && left.metadata == right.metadata
      && left.effect == right.effect
      && left.confirm == right.confirm
  }

  private static func sameCatalog(_ lhs: [Candidate], _ rhs: [Candidate]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    return zip(lhs, rhs).allSatisfy(sameCandidate)
  }

  /// Drop one plugin's catalog (unload or `failed` park). Increments its drop
  /// epoch so any concurrent `publish` or `patch` aborts without resurrecting
  /// dropped rows.
  func drop(pluginID: String) {
    lock.lock()
    dropEpochs[pluginID, default: 0] &+= 1
    let removed = catalogs.removeValue(forKey: pluginID) != nil
    lock.unlock()
    if removed {
      scheduleNotify()
    }
  }

  /// Manager shutdown: clear everything without a change tick.
  func removeAll() {
    lock.lock()
    clearEpoch &+= 1
    catalogs.removeAll()
    lock.unlock()
  }

  /// Value-snapshot read of one plugin's rows; `[]` when nothing published.
  func rows(for pluginID: String) -> [Candidate] {
    lock.lock()
    defer { lock.unlock() }
    return catalogs[pluginID]?.entry.rows ?? []
  }

  func entry(for pluginID: String) -> Entry? {
    lock.lock()
    defer { lock.unlock() }
    return catalogs[pluginID]?.entry
  }

  func publishedPluginIDs() -> [String] {
    lock.lock()
    defer { lock.unlock() }
    return catalogs.keys.sorted()
  }

  private func scheduleNotify() {
    lock.lock()
    if notifyScheduled {
      lock.unlock()
      return
    }
    let delay: TimeInterval
    if let last = lastNotifyAt {
      delay = max(0, notifyInterval - Date().timeIntervalSince(last))
    } else {
      delay = 0
    }
    notifyScheduled = true
    lock.unlock()
    PollScheduler.shared.scheduleOnce(
      notifyClientID, afterMs: Int((delay * 1000).rounded(.up)), priority: .normal, on: .main
    ) { [weak self] in
      guard let self else { return }
      self.lock.lock()
      self.notifyScheduled = false
      self.lastNotifyAt = Date()
      self.lock.unlock()
      self.onCatalogsChanged?()
    }
  }
}

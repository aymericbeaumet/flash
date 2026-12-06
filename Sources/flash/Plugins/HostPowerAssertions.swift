import Foundation
import IOKit.pwr_mgt
import os

/// Error returned when an IOKit power-assertion call fails.
struct PowerAssertionError: Error, Sendable, Equatable {
  let status: Int32
}

/// Backend seam for IOKit power-management assertions so `HostPowerAssertions`
/// can be unit-tested without keeping the test machine awake.
protocol PowerAssertionBackend: Sendable {
  func acquire(seconds: UInt64?) -> Result<[UInt32], PowerAssertionError>
  func release(ids: [UInt32])
}

/// Live macOS IOKit power-assertion backend implementing `caffeinate -dimsu`.
struct IOKitPowerAssertionBackend: PowerAssertionBackend {
  static let assertionName = "Flash caffeinate" as CFString
  static let assertionTypes: [CFString] = [
    kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
    kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
    "PreventDiskIdle" as CFString,
    kIOPMAssertionTypePreventSystemSleep as CFString,
  ]

  func acquire(seconds: UInt64?) -> Result<[UInt32], PowerAssertionError> {
    let timeout = Double(seconds ?? 0)
    var taken: [IOPMAssertionID] = []
    taken.reserveCapacity(Self.assertionTypes.count + 1)

    for assertionType in Self.assertionTypes {
      var id: IOPMAssertionID = 0
      let status = IOPMAssertionCreateWithDescription(
        assertionType,
        Self.assertionName,
        nil,
        nil,
        nil,
        timeout,
        nil,
        &id)
      if status != kIOReturnSuccess {
        release(ids: taken)
        return .failure(PowerAssertionError(status: status))
      }
      taken.append(id)
    }

    // Wakes a sleeping display; powerd may decline on a closed lid, in which
    // case the keep-awake assertions stand without it.
    var activityID: IOPMAssertionID = 0
    let activityStatus = IOPMAssertionDeclareUserActivity(
      Self.assertionName, kIOPMUserActiveLocal, &activityID)
    if activityStatus == kIOReturnSuccess {
      taken.append(activityID)
    }
    return .success(taken)
  }

  func release(ids: [UInt32]) {
    for id in ids {
      _ = IOPMAssertionRelease(id)
    }
  }
}

/// Host-owned registry of keep-awake power assertions (`host.power`), tracked
/// per `pluginID` so:
/// - one plugin can never release another plugin's assertions; and
/// - every assertion held by a plugin is automatically released when that
///   plugin stops, crashes, reloads, or when the resident shuts down.
final class HostPowerAssertions: @unchecked Sendable {
  private let backend: any PowerAssertionBackend
  private let lock = OSAllocatedUnfairLock(initialState: [String: Set<UInt32>]())

  init(backend: any PowerAssertionBackend = IOKitPowerAssertionBackend()) {
    self.backend = backend
  }

  func acquire(pluginID: String, seconds: UInt64?) -> Result<[UInt32], PowerAssertionError> {
    let result = backend.acquire(seconds: seconds)
    if case .success(let ids) = result {
      lock.withLock { held in
        held[pluginID, default: []].formUnion(ids)
      }
    }
    return result
  }

  func release(pluginID: String, ids: [UInt32]) {
    let ownedToRelease: [UInt32] = lock.withLock { held in
      guard var set = held[pluginID] else { return [] }
      var owned: [UInt32] = []
      owned.reserveCapacity(ids.count)
      for id in ids where set.remove(id) != nil {
        owned.append(id)
      }
      if set.isEmpty {
        held.removeValue(forKey: pluginID)
      } else {
        held[pluginID] = set
      }
      return owned
    }
    if !ownedToRelease.isEmpty {
      backend.release(ids: ownedToRelease)
    }
  }

  func pluginStopped(pluginID: String) {
    let toRelease: [UInt32] = lock.withLock { held in
      guard let removed = held.removeValue(forKey: pluginID) else { return [] }
      return Array(removed)
    }
    if !toRelease.isEmpty {
      backend.release(ids: toRelease)
    }
  }

  func shutdown() {
    let toRelease: [UInt32] = lock.withLock { held in
      let all = held.values.flatMap { $0 }
      held.removeAll()
      return all
    }
    if !toRelease.isEmpty {
      backend.release(ids: toRelease)
    }
  }

  func heldIDs(for pluginID: String) -> Set<UInt32> {
    lock.withLock { $0[pluginID] ?? [] }
  }
}

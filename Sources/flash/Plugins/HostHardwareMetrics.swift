import Darwin
import Foundation
import IOKit
import IOKit.ps

/// Error returned when a macOS hardware telemetry query fails.
struct HardwareMetricsError: Error, Sendable, Equatable {
  let message: String
  init(_ message: String) { self.message = message }
}

/// Provider seam for `host.hardware` telemetry so unit tests can run cleanly
/// with synthetic snapshots or against live macOS kernel/IOKit interfaces.
protocol HardwareMetricsProviding: Sendable {
  func cpu() -> Result<ProtocolV1.HostHardwareCpuReply, HardwareMetricsError>
  func gpu() -> Result<ProtocolV1.HostHardwareGpuReply, HardwareMetricsError>
  func memory() -> Result<ProtocolV1.HostHardwareMemoryReply, HardwareMetricsError>
  func storage(includeVolumes: Bool)
    -> Result<ProtocolV1.HostHardwareStorageReply, HardwareMetricsError>
  func interfaces() -> Result<ProtocolV1.HostHardwareInterfacesReply, HardwareMetricsError>
  func routes(family: ProtocolV1.HardwareRouteFamily)
    -> Result<ProtocolV1.HostHardwareRoutesReply, HardwareMetricsError>
  func power(includeSmartBattery: Bool)
    -> Result<ProtocolV1.HostHardwarePowerReply, HardwareMetricsError>
}

/// Host-side macOS hardware telemetry (`host.hardware`). Reads aggregate kernel
/// counters (`host_processor_info`, `getloadavg`, `host_statistics64`,
/// `sysctl`, `getfsstat`/`statfs`, `IOKit` registry, `IOPowerSources`) on a
/// dedicated serial `.utility` queue — never touching user files, process args,
/// or screen pixels.
final class HostHardwareMetrics: @unchecked Sendable {
  let provider: any HardwareMetricsProviding
  let queue: DispatchQueue

  init(
    provider: any HardwareMetricsProviding = MacOSHardwareMetricsProvider(),
    queue: DispatchQueue = DispatchQueue(label: "flash.hardware-metrics", qos: .utility)
  ) {
    self.provider = provider
    self.queue = queue
  }
}

struct MacOSHardwareMetricsProvider: HardwareMetricsProviding {
  // MARK: - CPU

  func cpu() -> Result<ProtocolV1.HostHardwareCpuReply, HardwareMetricsError> {
    var cpuCount: natural_t = 0
    var info: processor_info_array_t?
    var infoCount: mach_msg_type_number_t = 0
    let status = host_processor_info(
      mach_host_self(),
      PROCESSOR_CPU_LOAD_INFO,
      &cpuCount,
      &info,
      &infoCount)
    guard status == KERN_SUCCESS, let info else {
      return .failure(HardwareMetricsError("host_processor_info failed with status \(status)"))
    }
    defer {
      let byteCount = vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.size)
      vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), byteCount)
    }

    let states = Int(CPU_STATE_MAX)
    let totalCount = Int(infoCount)
    var user: UInt64 = 0
    var system: UInt64 = 0
    var idle: UInt64 = 0
    var nice: UInt64 = 0
    for cpuIndex in 0..<Int(cpuCount) {
      let base = cpuIndex * states
      guard base + states <= totalCount else { break }
      user &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
      system &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
      idle &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
      nice &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
    }

    var loads = [Double](repeating: 0, count: 3)
    let filled = getloadavg(&loads, 3)
    guard filled == 3 else {
      return .failure(HardwareMetricsError("getloadavg returned \(filled)"))
    }
    return .success(
      ProtocolV1.HostHardwareCpuReply(
        user: user,
        system: system,
        idle: idle,
        nice: nice,
        load1: loads[0],
        load5: loads[1],
        load15: loads[2]))
  }

  // MARK: - GPU

  func gpu() -> Result<ProtocolV1.HostHardwareGpuReply, HardwareMetricsError> {
    let services: [io_object_t]
    switch Self.matchingServices("IOAccelerator") {
    case .success(let list): services = list
    case .failure(let error): return .failure(error)
    }
    defer { for service in services { IOObjectRelease(service) } }

    let accelerators: [ProtocolV1.HardwareGpu] = services.map { service in
      let name = Self.registryEntryName(service)
      let model = Self.registryProperty(service, key: "model").flatMap(Self.cfAsText)
      let performance =
        Self.registryProperty(service, key: "PerformanceStatistics").map(Self.cfNumericEntries)
        ?? [:]
      return ProtocolV1.HardwareGpu(name: name, model: model, performance: performance)
    }
    return .success(ProtocolV1.HostHardwareGpuReply(accelerators: accelerators))
  }

  // MARK: - Memory

  func memory() -> Result<ProtocolV1.HostHardwareMemoryReply, HardwareMetricsError> {
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(
      MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &stats) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
        host_statistics64(mach_host_self(), HOST_VM_INFO64, rebound, &count)
      }
    }
    guard status == KERN_SUCCESS else {
      return .failure(HardwareMetricsError("host_statistics64 failed with status \(status)"))
    }
    let pageSize = sysconf(_SC_PAGESIZE)
    guard pageSize > 0 else {
      return .failure(HardwareMetricsError("sysconf(_SC_PAGESIZE) failed"))
    }
    guard let totalBytes: UInt64 = Self.sysctlValue("hw.memsize") else {
      return .failure(HardwareMetricsError("sysctlbyname(hw.memsize) failed"))
    }
    guard let swap: xsw_usage = Self.sysctlValue("vm.swapusage") else {
      return .failure(HardwareMetricsError("sysctlbyname(vm.swapusage) failed"))
    }
    let pressureLevel: Int32? = Self.sysctlValue("kern.memorystatus_level")
    return .success(
      ProtocolV1.HostHardwareMemoryReply(
        totalBytes: totalBytes,
        pageSize: UInt64(pageSize),
        freePages: UInt64(stats.free_count),
        speculativePages: UInt64(stats.speculative_count),
        wiredPages: UInt64(stats.wire_count),
        compressorPages: UInt64(stats.compressor_page_count),
        swapTotalBytes: swap.xsu_total,
        swapUsedBytes: swap.xsu_used,
        pressureLevel: pressureLevel))
  }

  // MARK: - Storage

  func storage(includeVolumes: Bool)
    -> Result<ProtocolV1.HostHardwareStorageReply, HardwareMetricsError>
  {
    let services: [io_object_t]
    switch Self.matchingServices("IOBlockStorageDriver") {
    case .success(let list): services = list
    case .failure(let error): return .failure(error)
    }
    defer { for service in services { IOObjectRelease(service) } }

    var drivers: [ProtocolV1.HardwareBlockStorage] = []
    drivers.reserveCapacity(services.count)
    for service in services {
      var registryID: UInt64 = 0
      guard IORegistryEntryGetRegistryEntryID(service, &registryID) == KERN_SUCCESS else {
        continue
      }
      let statsDict =
        Self.registryProperty(service, key: "Statistics") as? [String: Any] ?? [:]
      let bytesRead = Self.asUInt64(statsDict["Bytes (Read)"])
      let bytesWritten = Self.asUInt64(statsDict["Bytes (Write)"])
      drivers.append(
        ProtocolV1.HardwareBlockStorage(
          registryID: registryID, bytesRead: bytesRead, bytesWritten: bytesWritten))
    }

    let volumes: [ProtocolV1.HardwareLocalVolume]?
    if includeVolumes {
      switch Self.localVolumes() {
      case .success(let list): volumes = list
      case .failure(let error): return .failure(error)
      }
    } else {
      volumes = nil
    }
    return .success(
      ProtocolV1.HostHardwareStorageReply(blockDrivers: drivers, volumes: volumes))
  }

  private static func localVolumes() -> Result<
    [ProtocolV1.HardwareLocalVolume], HardwareMetricsError
  > {
    let count = getfsstat(nil, 0, MNT_NOWAIT)
    guard count >= 0 else { return .failure(HardwareMetricsError("getfsstat count failed")) }
    var mounts = [Darwin.statfs](repeating: Darwin.statfs(), count: Int(count) + 8)
    let byteCapacity = Int32(mounts.count * MemoryLayout<Darwin.statfs>.size)
    let filled = getfsstat(&mounts, byteCapacity, MNT_NOWAIT)
    guard filled >= 0 else { return .failure(HardwareMetricsError("getfsstat failed")) }

    let remoteTypes = remoteFilesystemTypes()
    var result: [ProtocolV1.HardwareLocalVolume] = []
    for index in 0..<min(Int(filled), mounts.count) {
      let mount = mounts[index]
      let fsType = cArrayString(mount.f_fstypename)
      if remoteTypes.contains(fsType) { continue }
      let mountPoint = cArrayString(mount.f_mntonname)
      var fresh = Darwin.statfs()
      let effective: Darwin.statfs
      let fd = Darwin.open(mountPoint, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
      if fd >= 0 {
        defer { Darwin.close(fd) }
        effective = fstatfs(fd, &fresh) == 0 ? fresh : mount
      } else {
        effective = mount
      }
      result.append(
        ProtocolV1.HardwareLocalVolume(
          mountPoint: cArrayString(effective.f_mntonname),
          blockSize: effective.f_bsize,
          blocks: effective.f_blocks,
          blocksAvailable: effective.f_bavail))
    }
    return .success(result)
  }

  private static func remoteFilesystemTypes() -> Set<String> {
    var mib: [Int32] = [CTL_VFS, VFS_GENERIC, VFS_MAXTYPENUM]
    var typeCount: Int32 = 0
    var len = MemoryLayout<Int32>.size
    guard sysctl(&mib, UInt32(mib.count), &typeCount, &len, nil, 0) == 0, typeCount > 0 else {
      return []
    }
    var remote = Set<String>()
    for typeNumber in 0..<typeCount {
      var confMIB: [Int32] = [CTL_VFS, VFS_GENERIC, VFS_CONF, typeNumber]
      var conf = vfsconf()
      var confLen = MemoryLayout<vfsconf>.size
      if sysctl(&confMIB, UInt32(confMIB.count), &conf, &confLen, nil, 0) == 0,
        (conf.vfc_flags & MNT_LOCAL) == 0
      {
        remote.insert(cArrayString(conf.vfc_name))
      }
    }
    return remote
  }

  // MARK: - Network Interfaces

  func interfaces() -> Result<ProtocolV1.HostHardwareInterfacesReply, HardwareMetricsError> {
    var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
    let buffer: [UInt8]
    switch Self.sysctlBuffer(&mib, label: "NET_RT_IFLIST2") {
    case .success(let bytes): buffer = bytes
    case .failure(let error): return .failure(error)
    }
    let parsed = Self.parseIflist2(buffer)
    return .success(ProtocolV1.HostHardwareInterfacesReply(interfaces: parsed))
  }

  static func parseIflist2(_ buffer: [UInt8]) -> [ProtocolV1.HardwareInterfaceCounters] {
    let ifmSize = MemoryLayout<if_msghdr>.size
    let ifm2Size = MemoryLayout<if_msghdr2>.size
    let sdlNlenOffset = 5
    let sdlDataOffset = 8

    var out: [ProtocolV1.HardwareInterfaceCounters] = []
    var offset = 0
    while offset + ifmSize <= buffer.count {
      let msgLen = Int(UInt16(buffer[offset]) | (UInt16(buffer[offset + 1]) << 8))
      let msgType = Int32(buffer[offset + 3])
      guard msgLen > 0, offset + msgLen <= buffer.count else { break }

      if msgType == RTM_IFINFO2, msgLen >= ifm2Size {
        var msg = if_msghdr2()
        withUnsafeMutableBytes(of: &msg) { dst in
          buffer.withUnsafeBytes { src in
            dst.copyBytes(from: UnsafeRawBufferPointer(rebasing: src[offset..<(offset + ifm2Size)]))
          }
        }
        let sdl = offset + ifm2Size
        let end = offset + msgLen
        if sdl + sdlDataOffset <= end {
          let nameLen = Int(buffer[sdl + sdlNlenOffset])
          let nameStart = sdl + sdlDataOffset
          if nameLen > 0, nameStart + nameLen <= end {
            let name = String(decoding: buffer[nameStart..<(nameStart + nameLen)], as: UTF8.self)
            out.append(
              ProtocolV1.HardwareInterfaceCounters(
                name: name,
                receivedBytes: msg.ifm_data.ifi_ibytes,
                sentBytes: msg.ifm_data.ifi_obytes))
          }
        }
      }
      offset += msgLen
    }
    return out
  }

  // MARK: - Default Routes

  func routes(family: ProtocolV1.HardwareRouteFamily)
    -> Result<ProtocolV1.HostHardwareRoutesReply, HardwareMetricsError>
  {
    let af: Int32 = family == .ipv4 ? AF_INET : AF_INET6
    var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, af, NET_RT_DUMP2, 0]
    let table: [UInt8]
    switch Self.sysctlBuffer(&mib, label: "NET_RT_DUMP2") {
    case .success(let bytes): table = bytes
    case .failure(let error): return .failure(error)
    }
    let indexes = Self.defaultRouteIndexes(table: table, family: family)
    let routes = indexes.map { idx in
      ProtocolV1.HardwareDefaultRoute(
        interfaceIndex: idx,
        interface: Self.interfaceName(index: idx))
    }
    return .success(ProtocolV1.HostHardwareRoutesReply(routes: routes))
  }

  private static func interfaceName(index: UInt16) -> String? {
    var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
    guard if_indextoname(UInt32(index), &name) != nil else { return nil }
    let str = String(cString: name)
    return str.isEmpty ? nil : str
  }

  static func defaultRouteIndexes(
    table: [UInt8], family: ProtocolV1.HardwareRouteFamily
  ) -> [UInt16] {
    let headerLen = MemoryLayout<rt_msghdr2>.size
    var indexes: [UInt16] = []
    var offset = 0
    while offset + headerLen <= table.count {
      var header = rt_msghdr2()
      withUnsafeMutableBytes(of: &header) { dst in
        table.withUnsafeBytes { src in
          dst.copyBytes(
            from: UnsafeRawBufferPointer(rebasing: src[offset..<(offset + headerLen)]))
        }
      }
      let messageLen = Int(header.rtm_msglen)
      guard messageLen >= headerLen, offset + messageLen <= table.count else { break }

      let cloned =
        (header.rtm_flags & RTF_WASCLONED) != 0 && (header.rtm_parentflags & RTF_PRCLONING) != 0
      let region = table[(offset + headerLen)..<(offset + messageLen)]
      let addresses = routeAddresses(region: region, present: header.rtm_addrs)
      if !cloned, isDefaultRoute(addresses: addresses, flags: header.rtm_flags, family: family) {
        indexes.append(header.rtm_index)
      }
      offset += messageLen
    }
    return indexes
  }

  private static func routeAddresses(
    region: ArraySlice<UInt8>, present: Int32
  ) -> [ArraySlice<UInt8>?] {
    let slotCount = Int(RTAX_MAX)
    var addresses = [ArraySlice<UInt8>?](repeating: nil, count: slotCount)
    var position = region.startIndex
    for slot in 0..<slotCount {
      guard (present & (1 << slot)) != 0 else { continue }
      guard position < region.endIndex else { break }
      let len = Int(region[position])
      let sliceEnd = min(position + len, region.endIndex)
      addresses[slot] = region[position..<sliceEnd]
      let step = len == 0 ? 4 : 1 + ((len - 1) | 3)
      position = min(position + step, region.endIndex)
    }
    return addresses
  }

  private static func copySockaddr(_ slice: ArraySlice<UInt8>?, count: Int) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: count)
    guard let slice else { return out }
    let n = min(slice.count, count)
    for i in 0..<n {
      out[i] = slice[slice.startIndex + i]
    }
    return out
  }

  private static func isDefaultRoute(
    addresses: [ArraySlice<UInt8>?], flags: Int32, family: ProtocolV1.HardwareRouteFamily
  ) -> Bool {
    guard let destination = addresses[Int(RTAX_DST)] else { return false }
    let mask = addresses[Int(RTAX_NETMASK)]
    switch family {
    case .ipv4:
      let dst = copySockaddr(destination, count: 16)
      let msk = copySockaddr(mask, count: 16)
      return Int32(dst[1]) == AF_INET
        && dst[4] == 0 && dst[5] == 0 && dst[6] == 0 && dst[7] == 0
        && (msk[0] == 0 || (msk[4] == 0 && msk[5] == 0 && msk[6] == 0 && msk[7] == 0))
    case .ipv6:
      let dst = copySockaddr(destination, count: 28)
      let msk = copySockaddr(mask, count: 28)
      let prefix: UInt32
      if msk[0] == 0 {
        prefix = 0
      } else {
        prefix = msk[8..<24].reduce(into: UInt32(0)) { total, byte in
          total += prefixBits(byte)
        }
      }
      return Int32(dst[1]) == AF_INET6
        && (flags & RTF_HOST) == 0
        && prefix == 0
        && dst[8..<24].allSatisfy { $0 == 0 }
    }
  }

  private static func prefixBits(_ byte: UInt8) -> UInt32 {
    switch byte {
    case 0xff: return 8
    case 0xfe: return 7
    case 0xfc: return 6
    case 0xf8: return 5
    case 0xf0: return 4
    case 0xe0: return 3
    case 0xc0: return 2
    case 0x80: return 1
    default: return 0
    }
  }

  // MARK: - Power & Smart Battery

  func power(includeSmartBattery: Bool)
    -> Result<ProtocolV1.HostHardwarePowerReply, HardwareMetricsError>
  {
    guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
      return .failure(HardwareMetricsError("IOPSCopyPowerSourcesInfo returned no snapshot"))
    }
    let providing = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String?
    var parsedSources: [ProtocolV1.HardwarePowerSource] = []
    if let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
      parsedSources.reserveCapacity(list.count)
      for item in list {
        guard
          let desc = IOPSGetPowerSourceDescription(blob, item)?.takeUnretainedValue()
            as? [String: Any]
        else { continue }
        parsedSources.append(
          ProtocolV1.HardwarePowerSource(
            state: desc["Power Source State"] as? String,
            currentCapacity: Self.asInt64(desc["Current Capacity"]),
            maxCapacity: Self.asInt64(desc["Max Capacity"]),
            isCharging: Self.asBool(desc["Is Charging"]),
            isCharged: Self.asBool(desc["Is Charged"]),
            isFinishingCharge: Self.asBool(desc["Is Finishing Charge"]),
            timeToEmpty: Self.asInt64(desc["Time to Empty"]),
            timeToFullCharge: Self.asInt64(desc["Time to Full Charge"])))
      }
    }
    let sources = ProtocolV1.HardwarePowerSources(providing: providing, sources: parsedSources)

    let smartBattery: ProtocolV1.HardwareSmartBattery?
    if includeSmartBattery {
      smartBattery = Self.readSmartBattery()
    } else {
      smartBattery = nil
    }
    return .success(
      ProtocolV1.HostHardwarePowerReply(sources: sources, smartBattery: smartBattery))
  }

  private static func readSmartBattery() -> ProtocolV1.HardwareSmartBattery? {
    guard case .success(let services) = matchingServices("AppleSmartBattery"),
      let first = services.first
    else { return nil }
    defer { for service in services { IOObjectRelease(service) } }
    var propsRef: Unmanaged<CFMutableDictionary>?
    guard
      IORegistryEntryCreateCFProperties(first, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
      let dict = propsRef?.takeRetainedValue() as? [String: Any]
    else { return nil }
    let adapterDetails = dict["AdapterDetails"] as? [String: Any]
    return ProtocolV1.HardwareSmartBattery(
      cycleCount: asInt64(dict["CycleCount"]),
      designCapacity: asInt64(dict["DesignCapacity"]),
      rawMaxCapacity: asInt64(dict["AppleRawMaxCapacity"]),
      nominalChargeCapacity: asInt64(dict["NominalChargeCapacity"]),
      temperature: asInt64(dict["Temperature"]),
      adapterWatts: asInt64(adapterDetails?["Watts"]),
      healthCondition: dict["BatteryHealthCondition"] as? String)
  }

  // MARK: - Helpers

  private static func sysctlValue<T>(_ name: String) -> T? {
    let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
    defer { value.deallocate() }
    var size = MemoryLayout<T>.size
    guard sysctlbyname(name, value, &size, nil, 0) == 0, size == MemoryLayout<T>.size else {
      return nil
    }
    return value.pointee
  }

  private static func sysctlBuffer(
    _ mib: inout [Int32], label: String
  ) -> Result<[UInt8], HardwareMetricsError> {
    var required = 0
    guard sysctl(&mib, UInt32(mib.count), nil, &required, nil, 0) == 0 else {
      return .failure(HardwareMetricsError("sysctl(\(label)) size query failed (errno \(errno))"))
    }
    if required == 0 { return .success([]) }
    // Headroom for table entries added between the two calls.
    var buffer = [UInt8](repeating: 0, count: required + 4096)
    var actual = buffer.count
    let status = buffer.withUnsafeMutableBytes { ptr in
      sysctl(&mib, UInt32(mib.count), ptr.baseAddress, &actual, nil, 0)
    }
    guard status == 0 else {
      return .failure(HardwareMetricsError("sysctl(\(label)) read failed (errno \(errno))"))
    }
    if actual < buffer.count {
      buffer.removeLast(buffer.count - actual)
    }
    return .success(buffer)
  }

  private static func matchingServices(
    _ className: String
  ) -> Result<[io_object_t], HardwareMetricsError> {
    guard let matching = IOServiceMatching(className) else {
      return .failure(HardwareMetricsError("IOServiceMatching(\(className)) failed"))
    }
    var iterator: io_iterator_t = 0
    let status = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
    guard status == KERN_SUCCESS else {
      return .failure(
        HardwareMetricsError(
          "IOServiceGetMatchingServices(\(className)) failed with status \(status)"))
    }
    defer { IOObjectRelease(iterator) }
    var services: [io_object_t] = []
    while true {
      let next = IOIteratorNext(iterator)
      if next == 0 { break }
      services.append(next)
    }
    return .success(services)
  }

  private static func registryEntryName(_ entry: io_object_t) -> String {
    var name = [CChar](repeating: 0, count: 128)
    guard IORegistryEntryGetName(entry, &name) == KERN_SUCCESS else { return "" }
    return String(cString: name)
  }

  private static func registryProperty(_ entry: io_object_t, key: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
      .takeRetainedValue()
  }

  private static func cfAsText(_ value: Any) -> String? {
    if let string = value as? String {
      return string.isEmpty ? nil : string
    }
    if let data = value as? Data {
      let trimmed = data.prefix(while: { $0 != 0 })
      let string = String(decoding: trimmed, as: UTF8.self)
      return string.isEmpty ? nil : string
    }
    return nil
  }

  private static func cfNumericEntries(_ value: Any) -> [String: Double] {
    guard let dict = value as? [String: Any] else { return [:] }
    var out: [String: Double] = [:]
    for (key, raw) in dict {
      guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
        continue
      }
      let d = number.doubleValue
      if d.isFinite {
        out[key] = d
      }
    }
    return out
  }

  private static func asBool(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
      return nil
    }
    return number.boolValue
  }

  private static func asInt64(_ value: Any?) -> Int64? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
      return nil
    }
    return number.int64Value
  }

  private static func asUInt64(_ value: Any?) -> UInt64? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
      return nil
    }
    let signed = number.int64Value
    return signed >= 0 ? UInt64(signed) : nil
  }

  private static func cArrayString<T>(_ tuple: T) -> String {
    withUnsafeBytes(of: tuple) { raw in
      let bytes = raw.prefix(while: { $0 != 0 })
      return String(decoding: bytes, as: UTF8.self)
    }
  }
}

import CryptoKit
import Foundation

/// Reads verified `FLSHMETA` v1 plugin manifest envelopes embedded directly in
/// standalone or universal Mach-O plugin binaries by `#[flash_plugin::main]`.
///
/// Envelope layout (zero `Unsafe*`, byte-exact match with
/// `Plugins/sdk/flash-plugin-macros/src/lib.rs`):
/// `[8B "FLSHMETA"][u32 LE version=1][u32 LE payload_len][u32 LE flags=0][32B SHA-256(payload)][payload UTF-8 JSON][8B "ATEMHSLF"]`.
enum BinaryMetadataReader {
  static let magic: [UInt8] = Array("FLSHMETA".utf8)
  static let trailer: [UInt8] = Array("ATEMHSLF".utf8)
  static let formatVersion: UInt32 = 1
  static let headerBytes = 8 + 4 + 4 + 4 + 32  // 52 bytes
  static let trailerBytes = 8
  static let maxPayloadBytes = 1_048_576  // 1 MiB

  enum ReadError: Error, Equatable, CustomStringConvertible {
    case fileUnreadable(String)
    case notFound
    case unsupportedVersion(UInt32)
    case unsupportedFlags(UInt32)
    case payloadTooLarge(Int)
    case truncated
    case invalidTrailer
    case checksumMismatch
    case invalidManifest(String)

    var description: String {
      switch self {
      case .fileUnreadable(let path): return "unable to read plugin binary at \(path)"
      case .notFound: return "no embedded FLSHMETA v1 metadata found in binary"
      case .unsupportedVersion(let ver): return "unsupported FLSHMETA version \(ver)"
      case .unsupportedFlags(let flags): return "unsupported FLSHMETA flags \(flags)"
      case .payloadTooLarge(let size): return "FLSHMETA payload exceeds 1 MiB (\(size) bytes)"
      case .truncated: return "truncated FLSHMETA metadata envelope"
      case .invalidTrailer: return "invalid FLSHMETA trailer marker"
      case .checksumMismatch: return "FLSHMETA SHA-256 checksum mismatch"
      case .invalidManifest(let detail): return "invalid embedded plugin manifest: \(detail)"
      }
    }
  }

  /// Extracts and verifies the raw JSON manifest payload from `binaryBytes`.
  ///
  /// Scans every `FLSHMETA` occurrence so universal (fat) Mach-O binaries with
  /// multiple architecture slices still succeed cleanly, verifying version,
  /// flags, bounds, trailer, and SHA-256 digest before accepting a candidate.
  static func extractPayload(from binaryBytes: [UInt8]) throws(ReadError) -> Data {
    let total = binaryBytes.count
    let minEnvelope = headerBytes + trailerBytes
    guard total >= minEnvelope else { throw .notFound }

    var searchIndex = 0
    var lastError: ReadError?

    while searchIndex <= total - minEnvelope {
      guard let offset = findMagic(in: binaryBytes, startingAt: searchIndex) else {
        break
      }
      do {
        return try parseEnvelope(in: binaryBytes, at: offset)
      } catch {
        lastError = error
        searchIndex = offset + 1
      }
    }

    throw lastError ?? .notFound
  }

  /// Extracts and verifies the raw JSON manifest payload from a binary file on
  /// disk using memory-mapped read without copying into intermediate buffers
  /// beyond the safe byte array.
  static func extractPayload(fromBinaryURL url: URL) throws(ReadError) -> Data {
    let data: Data
    do {
      data = try Data(contentsOf: url, options: .mappedIfSafe)
    } catch {
      throw .fileUnreadable(url.path)
    }
    return try extractPayload(from: Array(data))
  }

  /// Extracts, verifies, decodes, and validates a `PluginManifest` embedded
  /// inside `binaryURL`.
  static func readManifest(fromBinaryURL binaryURL: URL) throws -> PluginManifest {
    let payload = try extractPayload(fromBinaryURL: binaryURL)
    do {
      return try PluginManifest.decode(data: payload)
    } catch {
      throw ReadError.invalidManifest(String(describing: error))
    }
  }

  /// Finds the executable `flash-plugin-*` binary inside `directory` and reads
  /// its embedded `FLSHMETA` v1 manifest.
  static func readManifest(fromDirectory directory: URL) throws -> PluginManifest {
    let fm = FileManager.default
    guard
      let entries = try? fm.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles])
    else {
      throw ReadError.fileUnreadable(directory.path)
    }
    let candidates = entries.filter { url in
      let name = url.lastPathComponent
      return name.hasPrefix("flash-plugin-") && fm.isExecutableFile(atPath: url.path)
    }.sorted { $0.lastPathComponent < $1.lastPathComponent }

    guard let binary = candidates.first else {
      throw ReadError.notFound
    }
    return try readManifest(fromBinaryURL: binary)
  }

  /// Builds a valid `FLSHMETA` v1 envelope around `payload` (used by tests and
  /// packaging checks).
  static func encodeEnvelope(payload: Data, version: UInt32 = formatVersion, flags: UInt32 = 0)
    -> Data
  {
    var out: [UInt8] = []
    out.reserveCapacity(headerBytes + payload.count + trailerBytes)
    out.append(contentsOf: magic)
    appendU32LE(version, to: &out)
    appendU32LE(UInt32(payload.count), to: &out)
    appendU32LE(flags, to: &out)
    let digest = SHA256.hash(data: payload)
    out.append(contentsOf: digest)
    out.append(contentsOf: payload)
    out.append(contentsOf: trailer)
    return Data(out)
  }

  /// Computes the lowercase hex SHA-256 digest of a file on disk.
  static func sha256Hex(ofFileAt url: URL) throws(ReadError) -> String {
    let data: Data
    do {
      data = try Data(contentsOf: url, options: .mappedIfSafe)
    } catch {
      throw .fileUnreadable(url.path)
    }
    return sha256Hex(of: data)
  }

  /// Computes the lowercase hex SHA-256 digest of `data`.
  static func sha256Hex(of data: Data) -> String {
    let digest = SHA256.hash(data: data)
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  // MARK: - Private safe byte parsing

  private static func findMagic(in bytes: [UInt8], startingAt start: Int) -> Int? {
    let limit = bytes.count - magic.count
    guard start <= limit else { return nil }
    let first = magic[0]
    var index = start
    while index <= limit {
      if bytes[index] == first {
        var matched = true
        for offset in 1..<magic.count where bytes[index + offset] != magic[offset] {
          matched = false
          break
        }
        if matched { return index }
      }
      index += 1
    }
    return nil
  }

  private static func parseEnvelope(in bytes: [UInt8], at offset: Int) throws(ReadError) -> Data {
    guard bytes.count - offset >= headerBytes + trailerBytes else {
      throw .truncated
    }
    let version = readU32LE(bytes, at: offset + 8)
    guard version == formatVersion else {
      throw .unsupportedVersion(version)
    }
    let rawLength = readU32LE(bytes, at: offset + 12)
    guard let payloadLength = Int(exactly: rawLength), payloadLength <= maxPayloadBytes else {
      throw .payloadTooLarge(Int(min(UInt64(rawLength), UInt64(Int.max))))
    }
    let flags = readU32LE(bytes, at: offset + 16)
    guard flags == 0 else {
      throw .unsupportedFlags(flags)
    }
    let payloadStart = offset + headerBytes
    let trailerStart = payloadStart + payloadLength
    let envelopeEnd = trailerStart + trailerBytes
    guard envelopeEnd <= bytes.count else {
      throw .truncated
    }
    for i in 0..<trailerBytes where bytes[trailerStart + i] != trailer[i] {
      throw .invalidTrailer
    }
    let payload = Data(bytes[payloadStart..<trailerStart])
    let actualDigest = Array(SHA256.hash(data: payload))
    let expectedSlice = bytes[(offset + 20)..<(offset + 52)]
    guard actualDigest.elementsEqual(expectedSlice) else {
      throw .checksumMismatch
    }
    return payload
  }

  private static func readU32LE(_ bytes: [UInt8], at index: Int) -> UInt32 {
    UInt32(bytes[index])
      | (UInt32(bytes[index + 1]) << 8)
      | (UInt32(bytes[index + 2]) << 16)
      | (UInt32(bytes[index + 3]) << 24)
  }

  private static func appendU32LE(_ value: UInt32, to out: inout [UInt8]) {
    out.append(UInt8(truncatingIfNeeded: value))
    out.append(UInt8(truncatingIfNeeded: value >> 8))
    out.append(UInt8(truncatingIfNeeded: value >> 16))
    out.append(UInt8(truncatingIfNeeded: value >> 24))
  }
}

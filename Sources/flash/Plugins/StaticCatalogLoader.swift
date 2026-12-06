import FlashCore
import Foundation
import os

/// Loads declarative static JSON catalogs declared via `sources[].catalog_file`
/// in zero-process `PluginDataPack` manifests (e.g. `Plugins/emojis/emojis.json`).
///
/// Canonical V1 file format:
/// ```json
/// {
///   "kind": "emoji",
///   "subtitle": "emoji",
///   "rows": [
///     { "t": "😀 grinning face", "i": "😀", "p": "high", "a": "grinning", "k": "face|happy" }
///   ]
/// }
/// ```
/// Each row specifies `t` (title) plus optional `i` (insert text), `c` (copy text),
/// `u` (open URL), `s` (subtitle override), `p` (priority), `a` (aliases), `k` (keywords).
enum StaticCatalogLoader {
  private struct Document: Decodable {
    let kind: String?
    let subtitle: String?
    let rows: [Row]
  }

  private struct Row: Decodable {
    let t: String
    let i: String?
    let c: String?
    let u: String?
    let s: String?
    let p: String?
    let a: String?
    let k: String?
  }

  private struct CacheEntry {
    let modified: Date?
    let size: Int?
    let rows: [Candidate]
  }

  private static let cache = OSAllocatedUnfairLock<[String: CacheEntry]>(initialState: [:])

  static func loadRows(pluginID: String, root: URL, source: CandidateSourceDescriptor)
    -> [Candidate]
  {
    guard let filename = source.catalogFile else { return [] }
    let url = root.appendingPathComponent(filename)
    let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
    let modified = values?.contentModificationDate
    let size = values?.fileSize
    let cacheKey = "\(pluginID)|\(source.name)|\(url.path)"
    if let cached = cache.withLock({ $0[cacheKey] }),
      cached.modified == modified,
      cached.size == size
    {
      return cached.rows
    }

    guard let data = try? Data(contentsOf: url),
      let doc = try? JSONDecoder().decode(Document.self, from: data)
    else {
      FlashLog.error(
        "[plugins] static catalog unreadable",
        fields: ["id": pluginID, "source": source.name, "path": url.path])
      return []
    }

    let sourceID = "plugin:\(pluginID)"
    let defaultKind = doc.kind ?? "plugin"
    let defaultSubtitle = doc.subtitle
    let rows: [Candidate] = doc.rows.map { row in
      var metadata: [String: String] = [
        CandidateMetadataKey.source: source.name,
        CandidateMetadataKey.sourceID: sourceID,
        CandidateMetadataKey.kind: defaultKind,
      ]
      if let subtitle = row.s ?? defaultSubtitle, !subtitle.isEmpty {
        metadata[CandidateMetadataKey.subtitle] = subtitle
      }
      if let priority = row.p, !priority.isEmpty {
        metadata[CandidateMetadataKey.priority] = priority
      }
      if let aliases = row.a, !aliases.isEmpty {
        metadata[CandidateMetadataKey.aliases] = aliases
      }
      if let keywords = row.k, !keywords.isEmpty {
        metadata[CandidateMetadataKey.keywords] = keywords
      }
      let effect: CandidateEffect?
      if let insert = row.i {
        effect = .insertText(insert)
      } else if let copy = row.c {
        effect = .copyText(copy)
      } else if let rawURL = row.u, let openURL = URLParsing.url(rawURL),
        let scheme = openURL.scheme?.lowercased(), scheme == "https" || scheme == "http"
      {
        effect = .openURL(openURL.absoluteString)
      } else {
        effect = nil
      }
      return Candidate(title: row.t, metadata: metadata, effect: effect)
    }

    cache.withLock {
      $0[cacheKey] = CacheEntry(modified: modified, size: size, rows: rows)
    }
    return rows
  }
}

import CryptoKit
import Darwin
import Foundation

actor LifeIllustrationCache {
    struct FileStamp: Codable, Equatable, Sendable { let size: Int64, inode: UInt64, mtimeSec, mtimeNsec: Int }

    struct Snapshot: Codable, Sendable {
        var dateProjectionVersion = 1, cursor = "0", items: [String: LifeIllustration] = [:]
        var lastVerifiedSettings: LifeIllustrationSettings?, verifiedStamps: [String: FileStamp] = [:]
        init(cursor: String = "0", items: [String: LifeIllustration] = [:], lastVerifiedSettings: LifeIllustrationSettings? = nil, verifiedStamps: [String: FileStamp] = [:]) {
            self.cursor = cursor; self.items = items; self.lastVerifiedSettings = lastVerifiedSettings; self.verifiedStamps = verifiedStamps
        }
        private enum CodingKeys: String, CodingKey { case dateProjectionVersion, cursor, items, lastVerifiedSettings, verifiedStamps }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let v = try c.decodeIfPresent(Int.self, forKey: .dateProjectionVersion) ?? 0
            cursor = v < 1 ? "0" : (try c.decodeIfPresent(String.self, forKey: .cursor) ?? "0")
            items = try c.decodeIfPresent([String: LifeIllustration].self, forKey: .items) ?? [:]
            lastVerifiedSettings = try c.decodeIfPresent(LifeIllustrationSettings.self, forKey: .lastVerifiedSettings)
            verifiedStamps = try c.decodeIfPresent([String: FileStamp].self, forKey: .verifiedStamps) ?? [:]
        }
    }

    let directory: URL
    private var verified: [String: FileStamp] = [:], cachedSnapshot: Snapshot?
    init(directory: URL) { self.directory = directory }
    nonisolated static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    func load() throws -> Snapshot {
        if let cachedSnapshot { return cachedSnapshot }
        let file = directory.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: file.path) else { let empty = Snapshot(); cachedSnapshot = empty; return empty }
        let s = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
        for item in s.items.values { try item.validate() }
        verified.merge(s.verifiedStamps) { cur, _ in cur }; cachedSnapshot = s; return s
    }

    func allVerified(hashes: Set<String>) -> Bool {
        hashes.allSatisfy { h in fileStamp(directory.appendingPathComponent(h + ".png")).map { verified[h] == $0 } ?? false }
    }

    func verifiedURL(sha256: String) throws -> URL? {
        guard LifeIllustration.isSHA256(sha256) else { throw LifeIllustrationError.assetIntegrity }
        let url = directory.appendingPathComponent(sha256 + ".png")
        guard let stamp = fileStamp(url) else { return nil }
        if verified[sha256] == stamp { return url }
        guard Self.digest(try Data(contentsOf: url)) == sha256 else { try? FileManager.default.removeItem(at: url); verified.removeValue(forKey: sha256); return nil }
        verified[sha256] = stamp; return url
    }

    func saveAsset(_ data: Data, sha256: String) throws -> URL {
        guard LifeIllustration.isSHA256(sha256), Self.digest(data) == sha256 else { throw LifeIllustrationError.assetIntegrity }
        let url = directory.appendingPathComponent(sha256 + ".png")
        try AtomicFileIO.writeProtected(data, to: url, ensureDirectory: true)
        guard let stamp = fileStamp(url) else { throw LifeIllustrationError.assetIntegrity }
        verified[sha256] = stamp; return url
    }

    func saveSettings(_ settings: LifeIllustrationSettings?) throws {
        var s = try load()
        guard s.lastVerifiedSettings != settings || s.verifiedStamps != verified else { return }
        s.lastVerifiedSettings = settings; s.verifiedStamps = verified; try writeManifest(s)
    }

    func existingAssetURLs(for items: [LifeIllustration]) throws -> [String: URL] {
        let prev = verified; var urls: [String: URL] = [:]
        for item in items { for h in Set([item.thumbnailSha256, item.assetSha256]) where urls[h] == nil { if let u = try verifiedURL(sha256: h) { urls[h] = u } } }
        if verified != prev, var s = try? load(), s.verifiedStamps != verified { s.verifiedStamps = verified; try? writeManifest(s) }
        return urls
    }

    func apply(_ changes: [LifeIllustrationChange], cursor: String? = nil, keepHashes: Set<String> = []) throws -> Snapshot {
        var s = try load()
        for c in changes {
            switch c {
            case .illustration(let i): try i.validate(); s.items[i.id] = i
            case .tombstone(let i): guard i.deleted, !i.id.isEmpty else { throw LifeIllustrationError.invalidManifest }; s.items.removeValue(forKey: i.id)
            }
        }
        if let cursor { s.cursor = cursor }
        let ref = Set(s.items.values.flatMap { [$0.assetSha256, $0.thumbnailSha256] }).union(keepHashes)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where url.pathExtension == "png" && !ref.contains(url.deletingPathExtension().lastPathComponent) {
            try FileManager.default.removeItem(at: url); verified.removeValue(forKey: url.deletingPathExtension().lastPathComponent)
        }
        verified = verified.filter { ref.contains($0.key) }; s.verifiedStamps = verified; try writeManifest(s); return s
    }

    private func writeManifest(_ s: Snapshot) throws {
        try AtomicFileIO.writeProtected(try JSONEncoder().encode(s), to: directory.appendingPathComponent("manifest.json"), ensureDirectory: true)
        cachedSnapshot = s
    }

    private func fileStamp(_ url: URL) -> FileStamp? {
        var info = Darwin.stat()
        let ok = url.withUnsafeFileSystemRepresentation { $0.map { stat($0, &info) == 0 } ?? false }
        guard ok, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return FileStamp(size: info.st_size, inode: info.st_ino, mtimeSec: info.st_mtimespec.tv_sec, mtimeNsec: info.st_mtimespec.tv_nsec)
    }
}

import Foundation

/// Bounds a directory of debug WAV files so a day of wearing the earphone cannot fill the phone.
public enum DebugAudioFiles {
    /// Removes the oldest WAV files until the rest fit in `limit` bytes. Other files are left alone.
    public static func prune(_ directory: URL, toBytes limit: Int) {
        let keys: Set<URLResourceKey> = [.creationDateKey, .fileSizeKey, .isRegularFileKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        let dated = files.compactMap { url -> (url: URL, created: Date, bytes: Int)? in
            guard url.pathExtension == "wav", let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, let created = values.creationDate, let bytes = values.fileSize else { return nil }
            return (url, created, bytes)
        }.sorted { $0.created < $1.created }
        var total = dated.reduce(0) { $0 + $1.bytes }
        for file in dated where total > limit {
            if (try? FileManager.default.removeItem(at: file.url)) != nil { total -= file.bytes }
        }
    }
}

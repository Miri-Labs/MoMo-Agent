import Foundation
import ImageIO
import SwiftUI
import MoMoAgentClient
#if os(macOS)
import AppKit
typealias SpacePlatformImage = NSImage
#else
import UIKit
typealias SpacePlatformImage = UIImage
#endif

/// Three-tier off-MainActor thumbnail pipeline for Library ("资源库") media tiles:
/// - L1: bounded `NSCache` of display-ready decoded images (0ms synchronous hit)
/// - L2: immutable content-addressed JPEG files under `Caches/MoMoSpaceThumbs/{sha256}.jpg`
/// - L3: coalesced fetch from `GET /momo/v1/space/thumb/{sha256}` + EXIF-normalized `CGImageSource` decode
final class SpaceThumbnailCache: @unchecked Sendable {
    static let shared = SpaceThumbnailCache()

    private let memoryCache: NSCache<NSString, SpacePlatformImage>
    private let diskDirectory: URL
    private let coalescer = InFlightCoalescer()

    private actor InFlightCoalescer {
        private var tasks: [String: Task<SpacePlatformImage?, Never>] = [:]

        func run(
            key: String,
            operation: @escaping @Sendable () async -> SpacePlatformImage?
        ) async -> SpacePlatformImage? {
            if let existing = tasks[key] {
                return await existing.value
            }
            let task = Task { await operation() }
            tasks[key] = task
            let result = await task.value
            tasks.removeValue(forKey: key)
            return result
        }
    }

    init(diskDirectory: URL? = nil) {
        let cache = NSCache<NSString, SpacePlatformImage>()
        cache.countLimit = 240
        cache.totalCostLimit = 48 * 1024 * 1024
        self.memoryCache = cache
        if let diskDirectory {
            self.diskDirectory = diskDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.diskDirectory = caches.appendingPathComponent("MoMoSpaceThumbs", isDirectory: true)
        }
    }

    func cachedImage(for key: String) -> SpacePlatformImage? {
        memoryCache.object(forKey: key as NSString)
    }

    /// Reads immutable L2 thumbnail JPEG bytes if already cached on disk (used to seed instant frame-1 previews).
    func cachedJPEGData(for sha256: String) -> Data? {
        guard Self.isValidSHA256(sha256) else { return nil }
        let fileURL = diskDirectory.appendingPathComponent("\(sha256).jpg", isDirectory: false)
        return try? Data(contentsOf: fileURL, options: [.mappedIfSafe])
    }

    /// Loads and decodes a content-addressed Space thumbnail completely off MainActor.
    func loadThumbnail(
        sha256: String,
        maxPixelSize: CGFloat = 480,
        fetchRemote: @escaping @Sendable () async throws -> Data
    ) async -> SpacePlatformImage? {
        guard Self.isValidSHA256(sha256) else { return nil }
        if let hit = memoryCache.object(forKey: sha256 as NSString) {
            return hit
        }
        return await coalescer.run(key: sha256) { [weak self] in
            guard let self else { return nil }
            if let hit = self.memoryCache.object(forKey: sha256 as NSString) {
                return hit
            }
            let fileURL = self.diskDirectory.appendingPathComponent("\(sha256).jpg", isDirectory: false)
            if let diskData = try? Data(contentsOf: fileURL),
               let img = Self.decodeThumbnail(from: diskData, maxPixelSize: maxPixelSize) {
                self.storeInMemory(img, key: sha256)
                return img
            }
            guard let remoteData = try? await fetchRemote(), !remoteData.isEmpty else {
                return nil
            }
            guard let img = Self.decodeThumbnail(from: remoteData, maxPixelSize: maxPixelSize) else {
                return nil
            }
            // Persist only after ImageIO validates and decodes the payload so corrupt bytes never poison L2 cache.
            self.persistToDisk(remoteData, fileURL: fileURL)
            self.storeInMemory(img, key: sha256)
            return img
        }
    }

    /// Decodes legacy inline preview bytes off MainActor with EXIF transform applied.
    func loadInlinePreview(
        cacheKey: String,
        data: Data,
        maxPixelSize: CGFloat = 480
    ) async -> SpacePlatformImage? {
        if let hit = memoryCache.object(forKey: cacheKey as NSString) {
            return hit
        }
        return await coalescer.run(key: "inline:\(cacheKey)") { [weak self] in
            guard let self else { return nil }
            if let hit = self.memoryCache.object(forKey: cacheKey as NSString) {
                return hit
            }
            guard let img = Self.decodeThumbnail(from: data, maxPixelSize: maxPixelSize) else {
                return nil
            }
            self.storeInMemory(img, key: cacheKey)
            return img
        }
    }

    private func storeInMemory(_ image: SpacePlatformImage, key: String) {
        let cost = Self.estimatedByteCost(of: image)
        memoryCache.setObject(image, forKey: key as NSString, cost: cost)
    }

    private func persistToDisk(_ data: Data, fileURL: URL) {
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    private static func isValidSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            ("0"..."9").contains($0) || ("a"..."f").contains($0)
        }
    }

    /// EXIF-normalized downsampled decode via ImageIO + eager display preparation off MainActor.
    nonisolated static func decodeThumbnail(from data: Data, maxPixelSize: CGFloat = 480) -> SpacePlatformImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, Int(maxPixelSize.rounded())),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        #if os(macOS)
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #else
        let raw = UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
        return raw.preparingForDisplay() ?? raw
        #endif
    }

    private static func estimatedByteCost(of image: SpacePlatformImage) -> Int {
        #if os(macOS)
        let w = Int(image.size.width)
        let h = Int(image.size.height)
        return max(4096, w * h * 4)
        #else
        let w = Int(image.size.width * image.scale)
        let h = Int(image.size.height * image.scale)
        return max(4096, w * h * 4)
        #endif
    }
}

@ViewBuilder
func spaceSwiftUIImage(_ platformImage: SpacePlatformImage) -> Image {
    #if os(macOS)
    Image(nsImage: platformImage)
    #else
    Image(uiImage: platformImage)
    #endif
}

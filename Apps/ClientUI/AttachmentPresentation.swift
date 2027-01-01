import AVFoundation
import AVKit
import Foundation
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import MoMoAgentClient
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum ChatAttachmentAction: String, Equatable, Sendable {
    case preview
    case source
    case export
}

extension AgentAttachment {
    var displayFormat: String {
        if recording != nil { return String(localized: "录音引用") }
        if kind == .image { return String(localized: "照片") }
        if isVideoDocument {
            let suffix = (name as NSString).pathExtension.uppercased()
            return suffix.isEmpty ? "MP4" : String(suffix.prefix(8))
        }
        if isImmersiveStory { return name.contains("周记") ? String(localized: "周记") : "STORY" }
        if isHTMLDocument { return "HTML" }
        if isMarkdownDocument { return "MD" }
        let suffix = (name as NSString).pathExtension.uppercased()
        return suffix.isEmpty ? String(localized: "文本") : String(suffix.prefix(8))
    }
    var displayCardFormatLabel: String {
        if isMarkdownDocument { return "Markdown" }
        return displayFormat
    }
    var displaySize: String {
        if let recording { return String(localized: "\(recording.sessions.reduce(0) { $0 + $1.spanIDs.count }) 个片段") }
        return ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
    }
    var displayDuration: String? {
        guard let seconds = durationSeconds, seconds.isFinite, seconds > 0 else { return nil }
        let total = max(1, Int(seconds.rounded()))
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }
    var cardKind: String {
        if recording != nil { return "recording" }
        if kind == .image { return "image" }
        if isVideoDocument { return "video" }
        if isImmersiveStory { return "story" }
        if isHTMLDocument { return "html" }
        if isMarkdownDocument { return "markdown" }
        return "document"
    }
    var supportsRichDocumentPreview: Bool { text != nil && (isHTMLDocument || isMarkdownDocument) }

    var safeExportFilename: String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty { return cleaned }
        if isHTMLDocument { return "deliverable.html" }
        if isMarkdownDocument { return "deliverable.md" }
        if isVideoDocument { return "video.mp4" }
        return kind == .image ? "image.jpg" : "attachment.txt"
    }

    func writeTemporaryExportFile() -> URL? {
        guard let payload = data ?? text.map({ Data($0.utf8) }) ?? preview else { return nil }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-attachment-preview-\(UUID().uuidString.lowercased())", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)) != nil else { return nil }
        do {
            let fileURL = directory.appendingPathComponent(safeExportFilename, isDirectory: false)
            try payload.write(to: fileURL, options: .atomic)
            return fileURL
        } catch {
            try? FileManager.default.removeItem(at: directory)
            return nil
        }
    }
}

enum ClientAttachmentImportError: LocalizedError {
    case tooLarge, imageTooLarge, unreadable, unsupported, noText, tooMuchText
    var errorDescription: String? {
        switch self {
        case .tooLarge: String(localized: "这个文件超过 50 MB，请选择较小的文件。")
        case .imageTooLarge: String(localized: "图片超过 50 MB 上限，请选择较小的图片。")
        case .unreadable: String(localized: "无法读取这个文件，请重新选择。")
        case .unsupported: String(localized: "目前支持照片、PDF、HTML、Markdown 和文本文件，请选择这些格式。")
        case .noText: String(localized: "这个 PDF 没有可提取的文字。请将需要阅读的页面作为照片添加。")
        case .tooMuchText: String(localized: "文件文字过多，请拆分后再添加。")
        }
    }
}

enum ClientAttachmentImporter {
    static let allowedTypes: [UTType] = {
        var types: [UTType] = [.image, .mpeg4Movie, .quickTimeMovie, .movie, .pdf, .html, .plainText, .json, .sourceCode, .commaSeparatedText]
        for ext in ["md", "webm"] {
            if let ut = UTType(filenameExtension: ext), !types.contains(ut) {
                types.append(ut)
            }
        }
        return types
    }()

    nonisolated static func sanitizedAttachmentName(
        _ raw: String?,
        fallbackStem: String,
        fallbackExtension: String?,
        replaceExtension: Bool = false,
        requireImageExtension: Bool = false
    ) -> String {
        let collapsed = String((raw ?? "").map { ch -> Character in
            if ch == "/" { return "-" }
            if ch.isNewline { return " " }
            return ch
        })
        .replacingOccurrences(of: "\0", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)

        let safeBase = (collapsed == "." || collapsed == "..") ? "" : collapsed
        let rawExt = safeBase.isEmpty ? "" : (safeBase as NSString).pathExtension
        let extValid = !rawExt.isEmpty
            && rawExt.utf8.count <= 16
            && (!requireImageExtension || UTType(filenameExtension: rawExt.lowercased())?.conforms(to: .image) == true)

        let stem: String
        let finalExt: String
        if safeBase.isEmpty {
            stem = fallbackStem
            finalExt = fallbackExtension ?? ""
        } else if !extValid || replaceExtension {
            let strippedStem = rawExt.isEmpty ? safeBase : (safeBase as NSString).deletingPathExtension
            let cleanStem = strippedStem.trimmingCharacters(in: .whitespacesAndNewlines)
            stem = (cleanStem.isEmpty || cleanStem == "." || cleanStem == "..") ? fallbackStem : cleanStem
            finalExt = fallbackExtension ?? ""
        } else {
            let strippedStem = (safeBase as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
            stem = (strippedStem.isEmpty || strippedStem == "." || strippedStem == "..") ? fallbackStem : strippedStem
            finalExt = rawExt
        }

        let suffix = finalExt.isEmpty ? "" : ".\(finalExt)"
        let candidate = stem + suffix
        guard candidate.utf8.count > 256 else { return candidate }
        let maxStemBytes = max(1, 256 - suffix.utf8.count)
        func trimToUTF8Bytes(_ source: String, limit: Int) -> String {
            var out = ""
            var used = 0
            for ch in source {
                let bytes = String(ch).utf8.count
                if used + bytes > limit { break }
                out.append(ch)
                used += bytes
            }
            return out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let truncatedStem = trimToUTF8Bytes(stem, limit: maxStemBytes)
        if !truncatedStem.isEmpty { return truncatedStem + suffix }
        let truncatedFallback = trimToUTF8Bytes(fallbackStem, limit: maxStemBytes)
        return (truncatedFallback.isEmpty ? "f" : truncatedFallback) + suffix
    }

    nonisolated static func file(_ url: URL) throws -> AgentAttachment {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let pathURL = (url as NSURL).filePathURL ?? url
        let targetURL = pathURL.resolvingSymlinksInPath()
        let properties = try targetURL.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey, .isRegularFileKey])
        guard properties.isRegularFile == true, let size = properties.fileSize, size > 0 else { throw ClientAttachmentImportError.unreadable }
        guard size <= AgentAttachment.maxAttachmentBytes else { throw ClientAttachmentImportError.tooLarge }
        let rawName = pathURL.lastPathComponent.isEmpty ? targetURL.lastPathComponent : pathURL.lastPathComponent
        let ext = targetURL.pathExtension.lowercased()
        let type = properties.contentType ?? UTType(filenameExtension: ext)
        if type?.conforms(to: .image) == true { return try image(at: targetURL, name: rawName) }
        if type?.conforms(to: .movie) == true || ["mp4", "mov", "m4v", "webm"].contains(ext) {
            return try video(at: targetURL, name: sanitizedAttachmentName(rawName, fallbackStem: "video", fallbackExtension: ext.isEmpty ? "mp4" : ext), ext: ext, type: type)
        }
        let data = try Data(contentsOf: targetURL, options: .mappedIfSafe)
        guard data.count <= AgentAttachment.maxAttachmentBytes else { throw ClientAttachmentImportError.tooLarge }
        let text: String
        if type?.conforms(to: .pdf) == true {
            guard let document = PDFDocument(data: data), !document.isLocked else { throw ClientAttachmentImportError.unreadable }
            guard document.pageCount <= 200 else { throw ClientAttachmentImportError.tooMuchText }
            var pages: [String] = [], count = 0
            for index in 0..<document.pageCount {
                try Task.checkCancellation()
                let page = document.page(at: index)?.string ?? ""
                count += page.utf8.count
                guard count <= 256_000 else { throw ClientAttachmentImportError.tooMuchText }
                pages.append(page)
            }
            text = pages.joined(separator: "\n\n")
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ClientAttachmentImportError.noText }
        } else {
            let isKnownTextExt = ["md", "markdown", "html", "htm", "txt", "csv", "json"].contains(ext)
            let isSupportedType = type?.conforms(to: .text) == true || type?.conforms(to: .json) == true || type?.conforms(to: .html) == true || isKnownTextExt
            if !isSupportedType, ext.isEmpty || type == nil || type == .data || type?.isDynamic == true,
               let probe = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
               CGImageSourceGetCount(probe) > 0 {
                return try image(data, name: rawName)
            }
            guard isSupportedType,
                  let decoded = String(data: data, encoding: .utf8), !decoded.contains("\0") else { throw ClientAttachmentImportError.unsupported }
            text = decoded
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ClientAttachmentImportError.unreadable }
        guard text.utf8.count <= 256_000 else { throw ClientAttachmentImportError.tooMuchText }
        let mediaType: String
        if ext == "html" || ext == "htm" || type?.conforms(to: .html) == true {
            mediaType = "text/html"
        } else if ext == "md" || ext == "markdown" {
            mediaType = "text/markdown"
        } else {
            mediaType = type?.preferredMIMEType ?? "text/plain"
        }
        let safeName = sanitizedAttachmentName(rawName, fallbackStem: "attachment", fallbackExtension: ext.isEmpty ? "txt" : ext)
        return AgentAttachment(name: safeName, kind: .document, mediaType: mediaType, byteCount: data.count, text: text)
    }

    nonisolated static func video(at url: URL, name: String? = nil, ext: String? = nil, type: UTType? = nil) throws -> AgentAttachment {
        let properties = try? url.resourceValues(forKeys: [.fileSizeKey])
        if let size = properties?.fileSize {
            guard size > 0 else { throw ClientAttachmentImportError.unreadable }
            guard size <= AgentAttachment.maxAttachmentBytes else { throw ClientAttachmentImportError.tooLarge }
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard !data.isEmpty else { throw ClientAttachmentImportError.unreadable }
        guard data.count <= AgentAttachment.maxAttachmentBytes else { throw ClientAttachmentImportError.tooLarge }
        let resolvedExt = (ext ?? url.pathExtension).lowercased()
        let mediaType: String = switch resolvedExt {
        case "mov": "video/quicktime"
        case "m4v": "video/x-m4v"
        case "webm": "video/webm"
        default: type?.preferredMIMEType ?? "video/mp4"
        }
        let resolvedName = name ?? (url.lastPathComponent.isEmpty ? "video.\(resolvedExt.isEmpty ? "mp4" : resolvedExt)" : url.lastPathComponent)
        let (poster, duration) = extractVideoPosterAndDuration(from: url)
        return AgentAttachment(
            name: resolvedName,
            kind: .document,
            mediaType: mediaType,
            byteCount: data.count,
            data: data,
            preview: poster,
            durationSeconds: duration
        )
    }

    nonisolated static func extractVideoPosterAndDuration(from url: URL) -> (Data?, Double?) {
        let asset = AVURLAsset(url: url)
        let rawSeconds = CMTimeGetSeconds(asset.duration)
        let duration: Double? = (rawSeconds.isFinite && rawSeconds > 0 && rawSeconds <= 86_400)
            ? (rawSeconds * 10).rounded() / 10
            : nil
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        let captureTime = CMTime(seconds: min(0.2, max(0, (duration ?? 0) * 0.1)), preferredTimescale: 600)
        let cgImage = (try? generator.copyCGImage(at: captureTime, actualTime: nil))
            ?? (try? generator.copyCGImage(at: .zero, actualTime: nil))
        guard let cgImage else { return (nil, duration) }
        for quality in [0.78, 0.65, 0.50] {
            let output = NSMutableData()
            if let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, cgImage, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                if CGImageDestinationFinalize(destination), output.length > 0, output.length <= 64_000 {
                    return (output as Data, duration)
                }
            }
        }
        return (nil, duration)
    }

    nonisolated static func image(at url: URL, name: String? = nil) throws -> AgentAttachment {
        let properties = try? url.resourceValues(forKeys: [.fileSizeKey])
        if let size = properties?.fileSize {
            guard size > 0 else { throw ClientAttachmentImportError.unreadable }
            guard size <= AgentAttachment.maxAttachmentBytes else { throw ClientAttachmentImportError.tooLarge }
        }
        let rawData = try Data(contentsOf: url, options: .mappedIfSafe)
        let resolvedName = name ?? (url.lastPathComponent.isEmpty ? nil : url.lastPathComponent)
        return try image(rawData, name: resolvedName)
    }

    nonisolated static func image(_ data: Data, name: String? = nil) throws -> AgentAttachment {
        guard !data.isEmpty else { throw ClientAttachmentImportError.unreadable }
        guard data.count <= AgentAttachment.maxAttachmentBytes else { throw ClientAttachmentImportError.imageTooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else {
            throw ClientAttachmentImportError.unreadable
        }
        let payload: Data
        let mediaType: String
        let defaultExt: String
        let transcoded: Bool
        if let passthrough = passthroughFormat(for: source) {
            // Preserve the original image bytes untouched (no forced downscale or lossy re-encode).
            payload = data
            mediaType = passthrough.mediaType
            defaultExt = passthrough.ext
            transcoded = false
        } else {
            // Exotic format (e.g. TIFF/BMP/RAW): convert at full native resolution without downscaling.
            let converted = try fullResolutionFallback(from: source)
            guard converted.data.count <= AgentAttachment.maxAttachmentBytes else {
                throw ClientAttachmentImportError.imageTooLarge
            }
            payload = converted.data
            mediaType = converted.mediaType
            defaultExt = converted.ext
            transcoded = true
        }
        let finalName = sanitizedAttachmentName(
            name,
            fallbackStem: String(localized: "照片"),
            fallbackExtension: defaultExt,
            replaceExtension: transcoded,
            requireImageExtension: true
        )
        let preview = try makePreviewThumbnail(from: source)
        return AgentAttachment(
            name: finalName,
            kind: .image,
            mediaType: mediaType,
            byteCount: payload.count,
            data: payload,
            preview: preview
        )
    }

    nonisolated private static func passthroughFormat(for source: CGImageSource) -> (mediaType: String, ext: String)? {
        guard let rawType = CGImageSourceGetType(source) as String?,
              let utType = UTType(rawType) else { return nil }
        if utType.conforms(to: .jpeg) { return ("image/jpeg", "jpg") }
        if utType.conforms(to: .png) { return ("image/png", "png") }
        if utType.conforms(to: .webP) { return ("image/webp", "webp") }
        if utType.conforms(to: .heic) { return ("image/heic", "heic") }
        if utType.conforms(to: .heif) { return ("image/heif", "heif") }
        if utType.conforms(to: .gif) { return ("image/gif", "gif") }
        return nil
    }

    nonisolated private static func fullResolutionFallback(from source: CGImageSource) throws -> (data: Data, mediaType: String, ext: String) {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let height = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let maxSide = max(width, height)
        let hasAlpha = (props?[kCGImagePropertyHasAlpha] as? Bool) == true
        let targetType: UTType = hasAlpha ? .png : .jpeg
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxSide > 0 ? maxSide : 16_384),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ClientAttachmentImportError.unreadable
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, targetType.identifier as CFString, 1, nil) else {
            throw ClientAttachmentImportError.unreadable
        }
        let destOptions: CFDictionary? = targetType == .jpeg
            ? [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary
            : nil
        CGImageDestinationAddImage(destination, image, destOptions)
        guard CGImageDestinationFinalize(destination) else { throw ClientAttachmentImportError.unreadable }
        return (output as Data, targetType == .png ? "image/png" : "image/jpeg", targetType == .png ? "png" : "jpg")
    }

    nonisolated static func makePreviewThumbnail(from source: CGImageSource) throws -> Data {
        for (pixels, quality) in [(640, 0.78), (480, 0.72), (320, 0.65), (240, 0.55), (160, 0.50)] {
            let thumb = try jpeg(source, maximumPixels: pixels, quality: quality)
            if thumb.count <= 64_000 {
                return thumb
            }
        }
        return try jpeg(source, maximumPixels: 120, quality: 0.45)
    }

    nonisolated private static func jpeg(_ source: CGImageSource, maximumPixels: Int, quality: Double) throws -> Data {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maximumPixels,
            kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw ClientAttachmentImportError.unreadable }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { throw ClientAttachmentImportError.unreadable }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ClientAttachmentImportError.unreadable }
        return output as Data
    }
}

struct ClientAttachmentStrip: View {
    let attachments: [AgentAttachment]
    let remove: (UUID) -> Void
    var preview: (AgentAttachment) -> Void = { _ in }

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 12) {
                ForEach(attachments) { item in
                    ZStack(alignment: .topTrailing) {
                        if item.recording != nil {
                            Label(item.name, systemImage: "waveform")
                                .font(.system(size: 12, weight: .medium))
                                .padding(.leading, 12).padding(.trailing, 20)
                                .frame(height: 44)
                                .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 12))
                                .accessibilityIdentifier("assistant.recording-reference")
                        } else {
                            Button { preview(item) } label: {
                                Group {
                                    if item.isVideoDocument {
                                        ZStack {
                                            if let bytes = item.preview, let image = platformImage(from: bytes) {
                                                image.resizable().scaledToFill()
                                                    .frame(width: 96, height: 96).clipped().accessibilityHidden(true)
                                            } else {
                                                Color(red: 16/255, green: 17/255, blue: 22/255)
                                            }
                                            Color.black.opacity(0.22)
                                            Image(systemName: "play.fill")
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundStyle(.white)
                                                .offset(x: 1)
                                                .frame(width: 30, height: 30)
                                                .background(.ultraThinMaterial, in: Circle())
                                                .overlay(Circle().stroke(.white.opacity(0.32), lineWidth: 0.5))
                                            if let dur = item.displayDuration {
                                                Text(dur)
                                                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                                                    .foregroundStyle(.white)
                                                    .shadow(color: .black.opacity(0.7), radius: 2, y: 1)
                                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                                                    .padding(.trailing, 6)
                                                    .padding(.bottom, 5)
                                            }
                                        }
                                        .frame(width: 96, height: 96)
                                    } else if let bytes = item.preview ?? item.data, let image = platformImage(from: bytes) {
                                        image.resizable().scaledToFit()
                                            .frame(width: 96, height: 96).accessibilityHidden(true)
                                    } else {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(item.name).font(.system(size: 12)).lineLimit(2)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                            Text(item.displaySize).font(.system(size: 11)).foregroundStyle(MoMoPalette.muted)
                                            Spacer(minLength: 0)
                                            Text(item.displayFormat).font(.system(size: 10, weight: .medium))
                                                .foregroundStyle(MoMoPalette.muted).padding(.horizontal, 6).padding(.vertical, 2)
                                                .background(MoMoPalette.canvas, in: RoundedRectangle(cornerRadius: 5))
                                        }.padding(10).frame(width: 96, height: 96)
                                    }
                                }
                                .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 12))
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(MoMoPalette.muted.opacity(0.2), lineWidth: 0.5) }
                            }
                            .buttonStyle(.plain).accessibilityLabel("预览\(item.name)")
                        }
                        Button { remove(item.id) } label: {
                            Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                                .frame(width: 20, height: 20)
                                .background(MoMoPalette.canvas, in: Circle())
                                .overlay { Circle().strokeBorder(MoMoPalette.muted.opacity(0.25), lineWidth: 0.5) }
                                .frame(width: 36, height: 36).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).offset(x: 14, y: -14)
                        .accessibilityLabel("移除\(item.name)")
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("assistant.attachment.\(item.id)")
                }
            }.padding(.horizontal, 12).padding(.vertical, 10)
        }.scrollIndicators(.hidden).frame(height: attachments.allSatisfy { $0.recording != nil } ? 64 : 116)
    }

    private func platformImage(from data: Data) -> Image? {
        #if os(macOS)
        guard let nsImage = NSImage(data: data) else { return nil }
        return Image(nsImage: nsImage)
        #else
        guard let uiImage = UIImage(data: data) else { return nil }
        return Image(uiImage: uiImage)
        #endif
    }
}

#if DEBUG && os(iOS)
#Preview("录音引用 · 500 个片段") {
    @Previewable @State var attachments = [
        AgentAttachment(name: "录音 · 17:21–18:59", kind: .document,
                        mediaType: "application/vnd.momo.recording-reference", byteCount: 0,
                        recording: .init(libraryID: UUID(), sessions: [
                            .init(sessionID: UUID(), version: 1, generation: 0, spanIDs: (0..<500).map { _ in UUID() })
                        ]))
    ]
    ClientAttachmentStrip(attachments: attachments, remove: { id in attachments.removeAll { $0.id == id } })
}
#endif

struct AttachmentSpaceContext {
    let spaceStore: SpaceStore
    let itemID: String
    let title: String
    let messageID: String?
    let onAskMoMo: (() -> Void)?
    let onJumpToMessage: (() -> Void)?
}

struct ClientAttachmentPreview: View {
    private enum DocumentDisplayMode: String, CaseIterable, Identifiable {
        case preview
        case source
        var id: String { rawValue }
    }

    #if os(iOS)
    private struct StoryShareSheetItem: Identifiable {
        let id = UUID()
        let image: UIImage
    }
    #endif

    let attachment: AgentAttachment
    var initialAction: ChatAttachmentAction = .preview
    var loadAttachment: (@MainActor (AgentAttachment) async throws -> AgentAttachment)? = nil
    var cachedVideoURL: (@MainActor (AgentAttachment) async -> URL?)? = nil
    var streamVideo: (@Sendable (String, ClosedRange<Int64>?) async throws -> AgentByteStream)? = nil
    var resolveVideoFileURL: (@MainActor (AgentAttachment) async throws -> URL)? = nil
    var spaceContext: AttachmentSpaceContext? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @State private var displayMode: DocumentDisplayMode = .preview
    @State private var loadedAttachment: AgentAttachment?
    @State private var loadingRemote = false
    @State private var remoteLoadFailed = false
    @State private var loadNonce = 0
    @State private var exportURL: URL?
    @State private var exportURLIsTemporary = false
    @State private var exportFailed = false
    @State private var exportErrorMessage: String?
    @State private var exportingRemoteVideo = false
    @State private var exportTask: Task<Void, Never>?
    @State private var triggeredDirectExport = false
    @State private var videoSource: VideoPlaybackSource?
    @State private var videoReady = false
    @State private var videoPlaybackFailed = false
    #if os(iOS)
    @State private var storyShareItem: StoryShareSheetItem?
    @State private var directExportShareURL: URL?
    #endif

    init(
        attachment: AgentAttachment,
        initialAction: ChatAttachmentAction = .preview,
        loadAttachment: (@MainActor (AgentAttachment) async throws -> AgentAttachment)? = nil,
        cachedVideoURL: (@MainActor (AgentAttachment) async -> URL?)? = nil,
        streamVideo: (@Sendable (String, ClosedRange<Int64>?) async throws -> AgentByteStream)? = nil,
        resolveVideoFileURL: (@MainActor (AgentAttachment) async throws -> URL)? = nil,
        spaceContext: AttachmentSpaceContext? = nil
    ) {
        self.attachment = attachment
        self.initialAction = initialAction
        self.loadAttachment = loadAttachment
        self.cachedVideoURL = cachedVideoURL
        self.streamVideo = streamVideo
        self.resolveVideoFileURL = resolveVideoFileURL
        self.spaceContext = spaceContext
        _displayMode = State(initialValue: initialAction == .source ? .source : .preview)
    }

    private var isStarredInSpace: Bool {
        guard let ctx = spaceContext else { return false }
        return ctx.spaceStore.isStarred(ctx.itemID)
    }

    private var activeAttachment: AgentAttachment {
        if let loadedAttachment, loadedAttachment.id == attachment.id {
            return loadedAttachment
        }
        return attachment
    }

    private var loadTaskID: String {
        "\(attachment.id.uuidString)-\(loadNonce)"
    }

    var body: some View {
        Group {
            if activeAttachment.isImmersiveStory, initialAction == .preview {
                immersiveStoryContainer(html: activeAttachment.text)
            } else {
                standardPreviewBody
            }
        }
        .task(id: loadTaskID) { await loadAndPrepareAttachment() }
        .onDisappear { cleanupExportFile() }
    }

    @ViewBuilder
    private func immersiveStoryContainer(html: String?) -> some View {
        let charcoal = Color(red: 17 / 255.0, green: 17 / 255.0, blue: 16 / 255.0)
        #if os(macOS)
        ZStack(alignment: .topTrailing) {
            charcoal
            if let html {
                SandboxedDocumentWebView(
                    mode: .html(SandboxedDocumentWebView.normalizedHTML(html)),
                    dark: true,
                    isStory: true,
                    openExternalURL: handleStoryURL,
                    onStoryShareImage: presentStoryShareImage
                )
                .accessibilityIdentifier("attachmentPreview.storyWebView")
            } else {
                immersiveStoryLoadingContent
            }

            HStack(spacing: 8) {
                if let ctx = spaceContext {
                    storyMoreMenu(ctx, darkChrome: true)
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.84))
                        .frame(width: 30, height: 30)
                        .background(.white.opacity(0.10), in: Circle())
                        .overlay {
                            Circle().strokeBorder(.white.opacity(0.16), lineWidth: 0.5)
                        }
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("关闭")
                .accessibilityIdentifier("attachmentPreview.storyClose")
            }
            .padding(.top, 14)
            .padding(.trailing, 14)
        }
        .frame(minWidth: 460, idealWidth: 510, minHeight: 720, idealHeight: 790)
        .preferredColorScheme(.dark)
        #else
        ZStack(alignment: .topTrailing) {
            charcoal.ignoresSafeArea()
            if let html {
                SandboxedDocumentWebView(
                    mode: .html(SandboxedDocumentWebView.normalizedHTML(html)),
                    dark: true,
                    isStory: true,
                    openExternalURL: handleStoryURL,
                    onStoryShareImage: presentStoryShareImage
                )
                .ignoresSafeArea()
                .accessibilityIdentifier("attachmentPreview.storyWebView")
            } else {
                immersiveStoryLoadingContent
            }

            HStack(spacing: 10) {
                if let ctx = spaceContext {
                    storyMoreMenu(ctx, darkChrome: true)
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.88))
                        .frame(width: 32, height: 32)
                        .background(.black.opacity(0.36), in: Circle())
                        .overlay {
                            Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
                .accessibilityIdentifier("attachmentPreview.storyClose")
            }
            .padding(.top, 26)
            .padding(.trailing, 18)
        }
        .preferredColorScheme(.dark)
        .sheet(item: $storyShareItem) { payload in
            StoryActivityShareSheet(items: [payload.image])
                .ignoresSafeArea()
        }
        #endif
    }

    @ViewBuilder
    private var immersiveStoryLoadingContent: some View {
        VStack(spacing: 12) {
            if loadingRemote {
                ProgressView()
                    .tint(.white.opacity(0.84))
                Text("正在加载附件…")
                    .phoneText(.metadata)
                    .foregroundStyle(.white.opacity(0.64))
            } else if remoteLoadFailed {
                Text(activeAttachment.name)
                    .phoneText(.heading)
                    .foregroundStyle(.white.opacity(0.92))
                    .multilineTextAlignment(.center)
                Text("附件暂时无法加载，请检查连接后重试")
                    .phoneText(.metadata)
                    .foregroundStyle(.white.opacity(0.64))
                Button("重试") { loadNonce &+= 1 }
                    .buttonStyle(.bordered)
                    .tint(.white)
            } else {
                Text(activeAttachment.name)
                    .phoneText(.heading)
                    .foregroundStyle(.white.opacity(0.92))
                    .multilineTextAlignment(.center)
                Text("正在准备附件内容")
                    .phoneText(.metadata)
                    .foregroundStyle(.white.opacity(0.64))
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handleStoryURL(_ url: URL) {
        openURL(url)
        if url.scheme?.lowercased() == "momoagent" {
            dismiss()
        }
    }

    private func presentStoryShareImage(filename: String, data: Data) {
        #if os(macOS)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = filename.hasSuffix(".png") ? filename : "\(filename).png"
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let targetURL = panel.url else { return }
            try? data.write(to: targetURL, options: .atomic)
        }
        #else
        if let image = UIImage(data: data) {
            storyShareItem = StoryShareSheetItem(image: image)
        }
        #endif
    }

    @ViewBuilder
    private func spaceMenuItems(_ ctx: AttachmentSpaceContext) -> some View {
        let starred = ctx.spaceStore.isStarred(ctx.itemID)
        Button {
            Task {
                await ctx.spaceStore.toggleStar(
                    itemID: ctx.itemID,
                    messageID: ctx.messageID,
                    title: ctx.title
                )
            }
        } label: {
            Label(starred ? "取消收藏" : "收藏", systemImage: starred ? "bookmark.fill" : "bookmark")
        }
        if let onAskMoMo = ctx.onAskMoMo {
            Button(action: onAskMoMo) {
                Label("带去问 MoMo", systemImage: "bubble.left")
            }
        }
        if let onJumpToMessage = ctx.onJumpToMessage {
            Button(action: onJumpToMessage) {
                Label("回到原对话", systemImage: "arrowshape.turn.up.left")
            }
        }
    }

    @ViewBuilder
    private func storyMoreMenu(_ ctx: AttachmentSpaceContext, darkChrome: Bool) -> some View {
        let starred = ctx.spaceStore.isStarred(ctx.itemID)
        Menu {
            spaceMenuItems(ctx)
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(darkChrome ? .white.opacity(0.88) : MoMoPalette.ink)
                    .frame(width: darkChrome ? 32 : 30, height: darkChrome ? 32 : 30)
                    .background(darkChrome ? Color.black.opacity(0.36) : Color.clear, in: Circle())
                    .overlay {
                        if darkChrome {
                            Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
                        }
                    }
                if starred {
                    Circle()
                        .fill(darkChrome ? .white : MoMoPalette.ink)
                        .frame(width: 5.5, height: 5.5)
                        .offset(x: -4, y: 4)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("attachmentPreview.more")
    }

    @ViewBuilder
    private var standardPreviewBody: some View {
        let current = activeAttachment
        #if os(macOS)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(current.displayTitleWithoutExtension).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(current.displaySize)
                    .font(.caption)
                    .foregroundStyle(MoMoPalette.muted)
                Spacer(minLength: 8)
                if current.supportsRichDocumentPreview {
                    Picker("显示方式", selection: $displayMode) {
                        Text("预览").tag(DocumentDisplayMode.preview)
                        Text("源码").tag(DocumentDisplayMode.source)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 132)
                    .accessibilityIdentifier("attachmentPreview.modePicker")
                }
                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("attachmentPreview.share")
                } else if canExportRemoteVideoOnDemand {
                    Button { startRemoteVideoExport() } label: {
                        if exportingRemoteVideo {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(exportFailed ? "重试" : "分享", systemImage: "square.and.arrow.up")
                        }
                    }
                    .disabled(exportingRemoteVideo)
                    .accessibilityIdentifier("attachmentPreview.share")
                } else {
                    exportStatus
                }
                if let ctx = spaceContext {
                    storyMoreMenu(ctx, darkChrome: false)
                }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
            content
                .frame(
                    minWidth: current.supportsRichDocumentPreview ? 760 : (current.isVideoDocument ? 640 : 520),
                    idealWidth: current.supportsRichDocumentPreview ? 860 : (current.isVideoDocument ? 760 : 600),
                    minHeight: current.supportsRichDocumentPreview ? 560 : (current.isVideoDocument ? 420 : 400),
                    idealHeight: current.supportsRichDocumentPreview ? 680 : (current.isVideoDocument ? 500 : 460)
                )
        }
        .background(MoMoPalette.canvas)
        #else
        NavigationStack {
            VStack(spacing: 0) {
                if showsExportErrorBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(MoMoPalette.failure)
                        Text(exportErrorMessage ?? String(localized: "无法导出，请稍后重试。"))
                            .font(.footnote)
                            .foregroundStyle(MoMoPalette.failure)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        if canExportRemoteVideoOnDemand {
                            Button("重试") { startRemoteVideoExport() }
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(MoMoPalette.ink)
                        }
                        Button {
                            exportFailed = false
                            exportErrorMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(MoMoPalette.muted)
                        }
                        .accessibilityLabel("关闭提示")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(MoMoPalette.failureBackground)
                    .accessibilityIdentifier("attachmentPreview.exportError")
                }
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(MoMoPalette.canvas)
            .phoneSoftTopEdge()
            .navigationTitle(current.displayTitleWithoutExtension)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .accessibilityLabel("关闭")
                    .accessibilityIdentifier("attachmentPreview.close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if let ctx = spaceContext {
                            spaceMenuItems(ctx)
                            Divider()
                        }
                        if current.supportsRichDocumentPreview {
                            Button {
                                displayMode = displayMode == .preview ? .source : .preview
                            } label: {
                                Label(
                                    displayMode == .preview ? "查看源码" : "返回预览",
                                    systemImage: displayMode == .preview ? "chevron.left.forwardslash.chevron.right" : "doc.richtext"
                                )
                            }
                        }
                        if let exportURL {
                            ShareLink(item: exportURL) {
                                Label("分享 / 导出", systemImage: "square.and.arrow.up")
                            }
                        } else if canExportRemoteVideoOnDemand {
                            Button { startRemoteVideoExport() } label: {
                                Label(exportFailed ? "重试分享 / 导出" : "分享 / 导出", systemImage: "square.and.arrow.up")
                            }
                            .disabled(exportingRemoteVideo)
                        }
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            if exportingRemoteVideo {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 16, weight: .semibold))
                                    .frame(width: 30, height: 30)
                            }
                            if isStarredInSpace {
                                Circle()
                                    .fill(MoMoPalette.ink)
                                    .frame(width: 5.5, height: 5.5)
                                    .offset(x: -2, y: 4)
                            }
                        }
                    }
                    .accessibilityLabel("更多操作")
                    .accessibilityIdentifier("attachmentPreview.more")
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { directExportShareURL != nil },
            set: { if !$0 { directExportShareURL = nil } }
        )) {
            if let shareURL = directExportShareURL {
                StoryActivityShareSheet(items: [shareURL])
                    .ignoresSafeArea()
            }
        }
        #endif
    }

    @ViewBuilder private var exportStatus: some View {
        if exportFailed {
            Text("无法导出").phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
        } else {
            ProgressView().controlSize(.small).accessibilityLabel("正在准备导出")
        }
    }

    private var showsExportErrorBanner: Bool {
        let current = activeAttachment
        return exportFailed && !remoteLoadFailed && !(current.isVideoDocument && videoSource == nil)
    }

    private var canExportRemoteVideoOnDemand: Bool {
        let current = activeAttachment
        return current.isVideoDocument && current.needsRemotePayload && resolveVideoFileURL != nil && !remoteLoadFailed
    }

    private func startRemoteVideoExport() {
        guard !exportingRemoteVideo else { return }
        exportTask?.cancel()
        exportTask = Task { await downloadAndExportRemoteVideo() }
    }

    private func downloadAndExportRemoteVideo() async {
        guard !exportingRemoteVideo, let resolveVideoFileURL else { return }
        exportingRemoteVideo = true
        exportFailed = false
        exportErrorMessage = nil
        defer {
            exportingRemoteVideo = false
            exportTask = nil
        }
        do {
            let fileURL = try await resolveVideoFileURL(activeAttachment)
            guard !Task.isCancelled else { return }
            let previousURL = exportURL
            let previousTemp = exportURLIsTemporary
            exportURL = fileURL
            exportURLIsTemporary = false
            if previousTemp, let previousURL {
                try? FileManager.default.removeItem(at: previousURL.deletingLastPathComponent())
            }
            presentDirectExport(url: fileURL, filename: activeAttachment.safeExportFilename)
        } catch {
            if !Task.isCancelled {
                exportFailed = true
                exportErrorMessage = String(localized: "视频导出失败，请检查连接后重试。")
            }
        }
    }

    private func loadAndPrepareAttachment() async {
        guard !Task.isCancelled else { return }
        cleanupExportFile()
        exportFailed = false
        exportErrorMessage = nil
        remoteLoadFailed = false
        videoSource = nil
        videoReady = false
        videoPlaybackFailed = false
        var item = activeAttachment

        if item.isVideoDocument && item.needsRemotePayload {
            if initialAction == .export {
                if let resolveVideoFileURL {
                    loadingRemote = true
                    do {
                        let cachedURL = try await resolveVideoFileURL(item)
                        guard !Task.isCancelled else { return }
                        loadingRemote = false
                        exportURL = cachedURL
                        exportURLIsTemporary = false
                        videoSource = .localFile(cachedURL)
                        if !triggeredDirectExport {
                            triggeredDirectExport = true
                            presentDirectExport(url: cachedURL, filename: item.safeExportFilename)
                        }
                        return
                    } catch {
                        guard !Task.isCancelled else { return }
                        loadingRemote = false
                        remoteLoadFailed = true
                        exportFailed = true
                        return
                    }
                }
            } else {
                if let cachedVideoURL, let cachedURL = await cachedVideoURL(item) {
                    guard !Task.isCancelled else { return }
                    exportURL = cachedURL
                    exportURLIsTemporary = false
                    videoSource = .localFile(cachedURL)
                    return
                }
                if let sha = item.assetSHA256, streamVideo != nil {
                    videoSource = .remoteStream(
                        id: item.id,
                        sha256: sha,
                        mediaType: item.mediaType,
                        filename: item.safeExportFilename,
                        byteCount: Int64(item.byteCount)
                    )
                    return
                }
            }
        }

        if item.needsRemotePayload {
            guard let loadAttachment else {
                remoteLoadFailed = true
                exportFailed = true
                return
            }
            loadingRemote = true
            do {
                let resolved = try await loadAttachment(item)
                guard !Task.isCancelled else { return }
                guard !resolved.needsRemotePayload, (!resolved.isImmersiveStory || resolved.text != nil) else {
                    loadingRemote = false
                    remoteLoadFailed = true
                    exportFailed = true
                    return
                }
                loadedAttachment = resolved
                loadingRemote = false
                item = resolved
            } catch {
                guard !Task.isCancelled else { return }
                loadingRemote = false
                remoteLoadFailed = true
                exportFailed = true
                return
            }
        }
        if !item.isImmersiveStory || initialAction != .preview {
            await prepareExportFile(for: item)
            if item.isVideoDocument, let localURL = exportURL {
                videoSource = .localFile(localURL)
            }
        }
    }

    private func prepareExportFile(for item: AgentAttachment) async {
        guard !Task.isCancelled else { return }
        cleanupExportFile()
        exportFailed = false
        guard let url = await Task.detached(priority: .utility, operation: {
            item.writeTemporaryExportFile()
        }).value else {
            if !Task.isCancelled { exportFailed = true }
            return
        }
        guard !Task.isCancelled else {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            return
        }
        exportURL = url
        exportURLIsTemporary = true
        if initialAction == .export, !triggeredDirectExport {
            triggeredDirectExport = true
            presentDirectExport(url: url, filename: item.safeExportFilename)
        }
    }

    private func presentDirectExport(url: URL, filename: String) {
        #if os(macOS)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = filename
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let targetURL = panel.url else { return }
            try? FileManager.default.removeItem(at: targetURL)
            try? FileManager.default.copyItem(at: url, to: targetURL)
        }
        #else
        directExportShareURL = url
        #endif
    }

    private func cleanupExportFile() {
        exportTask?.cancel()
        exportTask = nil
        guard let exportURL else { return }
        let shouldDelete = exportURLIsTemporary
        let directory = exportURL.deletingLastPathComponent()
        self.exportURL = nil
        self.exportURLIsTemporary = false
        if shouldDelete {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @ViewBuilder private var content: some View {
        let current = activeAttachment
        if loadingRemote {
            VStack(spacing: 10) {
                ProgressView()
                Text("正在加载附件…").phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if remoteLoadFailed {
            VStack(spacing: 10) {
                Text(current.name).phoneText(.heading)
                Text("附件暂时无法加载，请检查连接后重试").phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
                Button("重试") { loadNonce &+= 1 }
                    .buttonStyle(.bordered)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if current.isVideoDocument {
            videoPreviewContent(current)
        } else if current.kind == .image, let data = current.data ?? current.preview, let image = platformImage(from: data) {
            ZoomableAttachmentImageView(image: image)
        } else if let text = current.text {
            if current.supportsRichDocumentPreview && displayMode == .preview {
                if current.isHTMLDocument {
                    SandboxedDocumentWebView(
                        mode: .html(SandboxedDocumentWebView.normalizedHTML(text)),
                        dark: colorScheme == .dark,
                        openExternalURL: { openURL($0) }
                    )
                    .accessibilityIdentifier("attachmentPreview.htmlWebView")
                } else if Bundle.main.url(forResource: "markdown-document", withExtension: "html", subdirectory: "Web") != nil {
                    SandboxedDocumentWebView(
                        mode: .markdown(text),
                        dark: colorScheme == .dark,
                        openExternalURL: { openURL($0) }
                    )
                    .accessibilityIdentifier("attachmentPreview.markdownWebView")
                } else {
                    sourceTextScrollView(text, monospaced: false)
                }
            } else {
                sourceTextScrollView(text, monospaced: current.supportsRichDocumentPreview)
            }
        } else {
            VStack(spacing: 8) {
                Text(current.name).phoneText(.heading)
                Text(current.displaySize).phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
                if current.data != nil && exportURL != nil {
                    Text("可分享或导出原文件").phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func videoPreviewContent(_ current: AgentAttachment) -> some View {
        if videoPlaybackFailed || (videoSource == nil && exportFailed) {
            VStack(spacing: 10) {
                Text(current.name).phoneText(.heading)
                Text("无法准备视频播放文件，请稍后重试").phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
                Button("重试") { loadNonce &+= 1 }
                    .buttonStyle(.bordered)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let source = videoSource {
            ZStack {
                NativeVideoPlayerView(
                    source: source,
                    streamVideo: streamVideo,
                    onReady: { videoReady = true },
                    onFailed: { videoPlaybackFailed = true }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .accessibilityIdentifier("attachmentPreview.videoPlayer")

                if !videoReady {
                    ZStack {
                        Color.black.opacity(0.6)
                        if let posterData = current.preview, let poster = platformImage(from: posterData) {
                            poster.resizable().scaledToFit()
                        }
                        ProgressView()
                            .tint(.white)
                            .padding(14)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.18), value: videoReady)
        } else if let posterData = current.preview, let poster = platformImage(from: posterData) {
            ZStack {
                Color.black
                poster.resizable().scaledToFit()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ZStack {
                Color.black
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func sourceTextScrollView(_ text: String, monospaced: Bool) -> some View {
        ScrollView {
            Group {
                if monospaced {
                    Text(text)
                        .font(.system(size: 13, design: .monospaced))
                } else {
                    Text(text).phoneText(.body)
                }
            }
            .foregroundStyle(MoMoPalette.ink)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .accessibilityIdentifier("attachmentPreview.sourceText")
    }

    private func platformImage(from data: Data) -> Image? {
        #if os(macOS)
        guard let nsImage = NSImage(data: data) else { return nil }
        return Image(nsImage: nsImage)
        #else
        guard let uiImage = UIImage(data: data) else { return nil }
        return Image(uiImage: uiImage)
        #endif
    }
}

#if os(iOS)
private struct StoryActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif

/// Full-bleed zoomable image viewer (pinch 1x–4x, double-tap 1x/2.2x, drag pan when zoomed).
private struct ZoomableAttachmentImageView: View {
    let image: Image
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geometry in
            image
                .resizable()
                .scaledToFit()
                .frame(width: geometry.size.width, height: geometry.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .contentShape(Rectangle())
                .gesture(
                    MagnifyGesture()
                        .onChanged { value in
                            let next = min(4.0, max(1.0, lastScale * value.magnification))
                            scale = next
                            if next <= 1.01 {
                                offset = .zero
                                lastOffset = .zero
                            }
                        }
                        .onEnded { _ in
                            lastScale = scale
                            if scale <= 1.02 {
                                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.85)) {
                                    scale = 1.0
                                    lastScale = 1.0
                                    offset = .zero
                                    lastOffset = .zero
                                }
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 8)
                        .onChanged { value in
                            guard scale > 1.05 else { return }
                            let maxX = (geometry.size.width * (scale - 1)) / 2
                            let maxY = (geometry.size.height * (scale - 1)) / 2
                            offset = CGSize(
                                width: min(maxX, max(-maxX, lastOffset.width + value.translation.width)),
                                height: min(maxY, max(-maxY, lastOffset.height + value.translation.height))
                            )
                        }
                        .onEnded { _ in
                            lastOffset = offset
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.84)) {
                        if scale > 1.15 {
                            scale = 1.0
                            lastScale = 1.0
                            offset = .zero
                            lastOffset = .zero
                        } else {
                            scale = 2.2
                            lastScale = 2.2
                        }
                    }
                }
        }
        .clipped()
    }
}

extension View {
    /// Presents immersive Story HTML attachments full-screen on iOS and borderless-chrome on macOS,
    /// while presenting standard documents, images, and videos in the regular preview sheet.
    @ViewBuilder
    func clientAttachmentPreviewPresenter(
        _ attachment: Binding<AgentAttachment?>,
        initialAction: ChatAttachmentAction = .preview,
        store: RemoteTaskStore?,
        spaceContext: AttachmentSpaceContext? = nil
    ) -> some View {
        self.clientAttachmentPreviewPresenter(
            attachment,
            initialAction: initialAction,
            loadAttachment: { item in
                guard let store else { throw URLError(.notConnectedToInternet) }
                return try await store.resolveAttachment(item)
            },
            cachedVideoURL: { item in
                guard let store, let sha = item.assetSHA256 else { return nil }
                return await store.cachedAttachmentFileURL(sha256: sha, filename: item.safeExportFilename)
            },
            streamVideo: store.map { s in
                { @Sendable sha, range in
                    try await s.streamConversationAttachment(sha256: sha, range: range)
                }
            },
            resolveVideoFileURL: { item in
                guard let store else { throw URLError(.notConnectedToInternet) }
                return try await store.resolveAttachmentFileURL(item, filename: item.safeExportFilename)
            },
            spaceContext: spaceContext
        )
    }

    @ViewBuilder
    func clientAttachmentPreviewPresenter(
        _ attachment: Binding<AgentAttachment?>,
        initialAction: ChatAttachmentAction = .preview,
        loadAttachment: (@MainActor (AgentAttachment) async throws -> AgentAttachment)? = nil,
        cachedVideoURL: (@MainActor (AgentAttachment) async -> URL?)? = nil,
        streamVideo: (@Sendable (String, ClosedRange<Int64>?) async throws -> AgentByteStream)? = nil,
        resolveVideoFileURL: (@MainActor (AgentAttachment) async throws -> URL)? = nil,
        spaceContext: AttachmentSpaceContext? = nil
    ) -> some View {
        let makePreview: (AgentAttachment) -> ClientAttachmentPreview = { item in
            ClientAttachmentPreview(
                attachment: item,
                initialAction: initialAction,
                loadAttachment: loadAttachment,
                cachedVideoURL: cachedVideoURL,
                streamVideo: streamVideo,
                resolveVideoFileURL: resolveVideoFileURL,
                spaceContext: spaceContext
            )
        }
        #if os(iOS)
        let storyBinding = Binding<AgentAttachment?>(
            get: { (attachment.wrappedValue?.isImmersiveStory == true && initialAction == .preview) ? attachment.wrappedValue : nil },
            set: { newValue in
                if newValue == nil, attachment.wrappedValue?.isImmersiveStory == true {
                    attachment.wrappedValue = nil
                } else if let newValue {
                    attachment.wrappedValue = newValue
                }
            }
        )
        let sheetBinding = Binding<AgentAttachment?>(
            get: { (attachment.wrappedValue != nil && !(attachment.wrappedValue?.isImmersiveStory == true && initialAction == .preview)) ? attachment.wrappedValue : nil },
            set: { newValue in
                if newValue == nil, attachment.wrappedValue != nil {
                    attachment.wrappedValue = nil
                } else if let newValue {
                    attachment.wrappedValue = newValue
                }
            }
        )
        self
            .fullScreenCover(item: storyBinding, content: makePreview)
            .sheet(item: sheetBinding, content: makePreview)
        #else
        self.sheet(item: attachment, content: makePreview)
        #endif
    }
}

#if os(iOS)
enum ClientVideoThumbnailOverlay {
    @MainActor
    static func install(
        on container: UIView,
        duration: String?,
        orbSize: CGFloat,
        iconPointSize: CGFloat,
        durationFontSize: CGFloat,
        durationInsets: UIEdgeInsets
    ) {
        let scrim = UIView()
        scrim.translatesAutoresizingMaskIntoConstraints = false
        scrim.backgroundColor = UIColor.black.withAlphaComponent(0.24)
        scrim.isUserInteractionEnabled = false
        container.addSubview(scrim)

        let orb = UIView()
        orb.translatesAutoresizingMaskIntoConstraints = false
        orb.isUserInteractionEnabled = false
        orb.backgroundColor = UIColor(white: 0.1, alpha: 0.56)
        orb.layer.cornerRadius = orbSize / 2
        orb.layer.borderWidth = orbSize >= 34 ? 0.75 : 0.5
        orb.layer.borderColor = UIColor.white.withAlphaComponent(0.35).cgColor
        let play = UIImageView(
            image: UIImage(
                systemName: "play.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: iconPointSize, weight: .semibold)
            )
        )
        play.translatesAutoresizingMaskIntoConstraints = false
        play.tintColor = .white
        orb.addSubview(play)
        container.addSubview(orb)

        NSLayoutConstraint.activate([
            scrim.topAnchor.constraint(equalTo: container.topAnchor),
            scrim.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            scrim.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrim.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            orb.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            orb.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            orb.widthAnchor.constraint(equalToConstant: orbSize),
            orb.heightAnchor.constraint(equalToConstant: orbSize),
            play.centerXAnchor.constraint(equalTo: orb.centerXAnchor, constant: 1),
            play.centerYAnchor.constraint(equalTo: orb.centerYAnchor),
        ])

        if let duration, !duration.isEmpty {
            let label = UILabel()
            label.translatesAutoresizingMaskIntoConstraints = false
            label.isUserInteractionEnabled = false
            label.text = duration
            label.font = .monospacedDigitSystemFont(ofSize: durationFontSize, weight: .semibold)
            label.textColor = .white
            label.layer.shadowColor = UIColor.black.cgColor
            label.layer.shadowOpacity = 0.75
            label.layer.shadowRadius = 2
            label.layer.shadowOffset = CGSize(width: 0, height: 1)
            container.addSubview(label)
            NSLayoutConstraint.activate([
                label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -durationInsets.right),
                label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -durationInsets.bottom),
            ])
        }
    }
}
#endif

enum VideoPlaybackSource: Equatable, Sendable {
    case localFile(URL)
    case remoteStream(id: UUID, sha256: String, mediaType: String, filename: String, byteCount: Int64)
}

/// Streams HTTP `Range` slices into `AVURLAsset` over localhost, Tailscale, or E2EE Relay
/// without buffering multi-MB video files in memory before frame 1.
final class AttachmentVideoResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private struct UncheckedRequest: @unchecked Sendable {
        let value: AVAssetResourceLoadingRequest
    }

    static let scheme = "momo-attachment-stream"

    let queue = DispatchQueue(label: "com.momoagent.video-resource-loader")
    private let sha256: String
    private let contentTypeIdentifier: String
    private var totalByteCount: Int64
    private let streamVideo: @Sendable (String, ClosedRange<Int64>?) async throws -> AgentByteStream
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var invalidated = false

    init(
        sha256: String,
        mediaType: String,
        filename: String,
        byteCount: Int64,
        streamVideo: @escaping @Sendable (String, ClosedRange<Int64>?) async throws -> AgentByteStream
    ) {
        self.sha256 = sha256
        self.contentTypeIdentifier = Self.resolveUTTypeIdentifier(mediaType: mediaType, filename: filename)
        self.totalByteCount = max(0, byteCount)
        self.streamVideo = streamVideo
        super.init()
    }

    static func makeAssetURL(sha256: String, filename: String) -> URL {
        let safeName = filename
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "video.mp4"
        return URL(string: "\(scheme)://attachment/\(sha256)/\(safeName)")
            ?? URL(string: "\(scheme)://attachment/\(sha256)/video.mp4")!
    }

    private static func resolveUTTypeIdentifier(mediaType: String, filename: String) -> String {
        let lower = mediaType.lowercased()
        if lower == "video/quicktime" { return UTType.quickTimeMovie.identifier }
        if lower == "video/mp4" { return UTType.mpeg4Movie.identifier }
        if let ut = UTType(mimeType: lower) { return ut.identifier }
        let ext = (filename as NSString).pathExtension.lowercased()
        if !ext.isEmpty, let ut = UTType(filenameExtension: ext) { return ut.identifier }
        return UTType.mpeg4Movie.identifier
    }

    static func parseContentRange(_ raw: String?) -> (start: Int64, end: Int64, total: Int64?)? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let spec = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let parts = spec.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let bounds = parts[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let start = Int64(bounds[0]),
              let end = Int64(bounds[1]),
              start >= 0, end >= start else { return nil }
        let totalStr = parts[1].trimmingCharacters(in: .whitespaces)
        let total: Int64? = totalStr == "*" ? nil : Int64(totalStr).flatMap { $0 > 0 ? $0 : nil }
        return (start, end, total)
    }

    func invalidate() {
        queue.async {
            self.invalidated = true
            let tasks = self.activeTasks.values
            self.activeTasks.removeAll()
            for task in tasks { task.cancel() }
        }
    }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work())
            }
        }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard !invalidated else { return false }
        let wantsInfo = loadingRequest.contentInformationRequest != nil
        guard totalByteCount > 0 || wantsInfo else { return false }
        let key = ObjectIdentifier(loadingRequest)
        let box = UncheckedRequest(value: loadingRequest)
        let knownTotal = totalByteCount
        let dataSpec: (start: Int64, end: Int64, requestedLength: Int64)?
        if let dataReq = loadingRequest.dataRequest {
            let start = dataReq.currentOffset
            guard start >= 0 else {
                loadingRequest.finishLoading(with: URLError(.badServerResponse))
                return true
            }
            if knownTotal > 0 {
                guard start < knownTotal else {
                    loadingRequest.finishLoading(with: URLError(.badServerResponse))
                    return true
                }
                let end = dataReq.requestsAllDataToEndOfResource
                    ? (knownTotal - 1)
                    : min(knownTotal - 1, start + Int64(max(1, dataReq.requestedLength)) - 1)
                dataSpec = (start, end, end - start + 1)
            } else {
                let len = Int64(max(1, min(dataReq.requestedLength, 65_536)))
                dataSpec = (start, start + len - 1, len)
            }
        } else {
            dataSpec = nil
        }

        let sha = sha256
        let uti = contentTypeIdentifier
        let fetcher = streamVideo
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let fetchRange: ClosedRange<Int64> = if let dataSpec {
                dataSpec.start...dataSpec.end
            } else {
                0...0
            }
            do {
                let stream = try await fetcher(sha, fetchRange)
                defer { stream.cancel() }
                let supportsRanges = stream.status == 206
                let parsedRange = supportsRanges ? Self.parseContentRange(stream.contentRange) : nil
                let resolvedTotal: Int64 = parsedRange?.total
                    ?? (stream.status == 200 ? stream.contentLength : nil)
                    ?? knownTotal
                let streamVideoType = stream.contentType
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .flatMap { $0.hasPrefix("video/") ? UTType(mimeType: $0)?.identifier : nil }
                let resolvedType = streamVideoType ?? uti
                if wantsInfo {
                    guard resolvedTotal > 0 else {
                        self.finish(box: box, key: key, error: URLError(.badServerResponse))
                        return
                    }
                    let infoActive: Bool = await self.onQueue {
                        if self.totalByteCount == 0 { self.totalByteCount = resolvedTotal }
                        guard !self.invalidated, !box.value.isCancelled, !box.value.isFinished else { return false }
                        if let info = box.value.contentInformationRequest {
                            info.contentType = resolvedType
                            info.contentLength = resolvedTotal
                            info.isByteRangeAccessSupported = supportsRanges
                        }
                        return true
                    }
                    guard infoActive else {
                        self.removeTask(key: key)
                        return
                    }
                }
                guard let dataSpec else {
                    self.finish(box: box, key: key, error: nil)
                    return
                }
                var streamOffset: Int64
                if supportsRanges {
                    if let parsedRange, parsedRange.start > dataSpec.start {
                        self.finish(box: box, key: key, error: URLError(.badServerResponse))
                        return
                    }
                    streamOffset = parsedRange?.start ?? dataSpec.start
                } else {
                    streamOffset = 0
                }
                let effectiveEnd = resolvedTotal > 0 ? min(dataSpec.end, resolvedTotal - 1) : dataSpec.end
                var remaining: Int64 = max(0, effectiveEnd - dataSpec.start + 1)
                for try await chunk in stream.chunks {
                    try Task.checkCancellation()
                    guard !chunk.isEmpty else { continue }
                    let chunkStart = streamOffset
                    let chunkEnd = streamOffset + Int64(chunk.count) - 1
                    streamOffset += Int64(chunk.count)
                    if chunkEnd < dataSpec.start { continue }
                    let sliceLower = Int(max(0, dataSpec.start - chunkStart))
                    let available = chunk.count - sliceLower
                    let take = Int(min(Int64(available), remaining))
                    guard take > 0 else { break }
                    let slice = (sliceLower == 0 && take == chunk.count)
                        ? chunk
                        : chunk.subdata(in: sliceLower..<(sliceLower + take))
                    remaining -= Int64(slice.count)
                    let stillActive: Bool = await self.onQueue {
                        guard !self.invalidated, !box.value.isCancelled, !box.value.isFinished else { return false }
                        box.value.dataRequest?.respond(with: slice)
                        return true
                    }
                    if !stillActive {
                        self.removeTask(key: key)
                        return
                    }
                    if remaining <= 0 {
                        break
                    }
                }
                if remaining > 0 {
                    self.finish(box: box, key: key, error: URLError(.networkConnectionLost))
                } else {
                    self.finish(box: box, key: key, error: nil)
                }
            } catch is CancellationError {
                self.removeTask(key: key)
            } catch {
                self.finish(box: box, key: key, error: error)
            }
        }
        activeTasks[key] = task
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        let key = ObjectIdentifier(loadingRequest)
        activeTasks.removeValue(forKey: key)?.cancel()
    }

    private func removeTask(key: ObjectIdentifier) {
        queue.async { self.activeTasks.removeValue(forKey: key) }
    }

    private func finish(box: UncheckedRequest, key: ObjectIdentifier, error: Error?) {
        queue.async {
            self.activeTasks.removeValue(forKey: key)
            guard !self.invalidated, !box.value.isCancelled, !box.value.isFinished else { return }
            if let error {
                box.value.finishLoading(with: error)
            } else {
                box.value.finishLoading()
            }
        }
    }
}

@MainActor
final class VideoPlayerCoordinator {
    var currentSource: VideoPlaybackSource?
    var player: AVPlayer?
    var loader: AttachmentVideoResourceLoader?
    var statusObservation: NSKeyValueObservation?
    private var installGeneration: UInt64 = 0
    #if os(iOS)
    private var configuredPlaybackAudioSession = false

    private func configureAudioSessionForPlayback() {
        let session = AVAudioSession.sharedInstance()
        // Preserve an active `.playAndRecord` earphone capture session (CODING_STANDARDS.md §5).
        guard session.category != .playAndRecord else { return }
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
            configuredPlaybackAudioSession = true
        } catch {
            // Non-fatal: AVPlayerViewController still attempts playback with system default route.
        }
    }

    private func restoreAudioSessionIfNeeded() {
        guard configuredPlaybackAudioSession else { return }
        configuredPlaybackAudioSession = false
        let session = AVAudioSession.sharedInstance()
        guard session.category != .playAndRecord else { return }
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }
    #endif

    func teardown() {
        installGeneration &+= 1
        statusObservation?.invalidate()
        statusObservation = nil
        (player?.currentItem?.asset as? AVURLAsset)?.cancelLoading()
        loader?.invalidate()
        loader = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        currentSource = nil
        #if os(iOS)
        restoreAudioSessionIfNeeded()
        #endif
    }

    func install(
        source: VideoPlaybackSource,
        streamVideo: (@Sendable (String, ClosedRange<Int64>?) async throws -> AgentByteStream)?,
        attach: (AVPlayer) -> Void,
        onReady: @escaping @MainActor () -> Void,
        onFailed: @escaping @MainActor () -> Void
    ) {
        teardown()
        let gen = installGeneration
        #if os(iOS)
        configureAudioSessionForPlayback()
        #endif
        let player: AVPlayer
        let loader: AttachmentVideoResourceLoader?
        switch source {
        case .localFile(let url):
            player = AVPlayer(url: url)
            loader = nil
        case .remoteStream(_, let sha256, let mediaType, let filename, let byteCount):
            if let streamVideo {
                let resourceLoader = AttachmentVideoResourceLoader(
                    sha256: sha256,
                    mediaType: mediaType,
                    filename: filename,
                    byteCount: byteCount,
                    streamVideo: streamVideo
                )
                let asset = AVURLAsset(url: AttachmentVideoResourceLoader.makeAssetURL(sha256: sha256, filename: filename))
                asset.resourceLoader.setDelegate(resourceLoader, queue: resourceLoader.queue)
                let avPlayer = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                avPlayer.automaticallyWaitsToMinimizeStalling = true
                player = avPlayer
                loader = resourceLoader
            } else {
                player = AVPlayer()
                loader = nil
            }
        }
        currentSource = source
        self.player = player
        self.loader = loader
        if let item = player.currentItem {
            statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                let status = item.status
                guard status == .readyToPlay || status == .failed else { return }
                Task { @MainActor [weak self] in
                    guard self?.installGeneration == gen else { return }
                    if status == .readyToPlay { onReady() } else { onFailed() }
                }
            }
        } else {
            Task { @MainActor [weak self] in
                guard self?.installGeneration == gen else { return }
                onFailed()
            }
        }
        attach(player)
        player.play()
    }
}

#if os(macOS)
struct NativeVideoPlayerView: NSViewRepresentable {
    let source: VideoPlaybackSource
    var streamVideo: (@Sendable (String, ClosedRange<Int64>?) async throws -> AgentByteStream)? = nil
    var onReady: @MainActor () -> Void = {}
    var onFailed: @MainActor () -> Void = {}

    func makeCoordinator() -> VideoPlayerCoordinator { VideoPlayerCoordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.updatesNowPlayingInfoCenter = false
        context.coordinator.install(source: source, streamVideo: streamVideo, attach: { view.player = $0 }, onReady: onReady, onFailed: onFailed)
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        guard context.coordinator.currentSource != source else { return }
        context.coordinator.install(source: source, streamVideo: streamVideo, attach: { nsView.player = $0 }, onReady: onReady, onFailed: onFailed)
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: VideoPlayerCoordinator) {
        coordinator.teardown()
        nsView.player = nil
    }
}
#else
struct NativeVideoPlayerView: UIViewControllerRepresentable {
    let source: VideoPlaybackSource
    var streamVideo: (@Sendable (String, ClosedRange<Int64>?) async throws -> AgentByteStream)? = nil
    var onReady: @MainActor () -> Void = {}
    var onFailed: @MainActor () -> Void = {}

    func makeCoordinator() -> VideoPlayerCoordinator { VideoPlayerCoordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = true
        controller.updatesNowPlayingInfoCenter = false
        context.coordinator.install(source: source, streamVideo: streamVideo, attach: { controller.player = $0 }, onReady: onReady, onFailed: onFailed)
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        guard context.coordinator.currentSource != source else { return }
        context.coordinator.install(source: source, streamVideo: streamVideo, attach: { uiViewController.player = $0 }, onReady: onReady, onFailed: onFailed)
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: VideoPlayerCoordinator) {
        coordinator.teardown()
        uiViewController.player = nil
    }
}
#endif

#if os(macOS)
private typealias SandboxedWebRepresentable = NSViewRepresentable
#else
private typealias SandboxedWebRepresentable = UIViewRepresentable
#endif

struct SandboxedDocumentWebView: SandboxedWebRepresentable {
    enum Mode: Equatable {
        case html(String)
        case markdown(String)
    }

    let mode: Mode
    let dark: Bool
    var isStory: Bool = false
    var openExternalURL: (URL) -> Void = { _ in }
    var onStoryShareImage: ((String, Data) -> Void)? = nil

    static func normalizedHTML(_ raw: String) -> String {
        let header = raw.prefix(4_096)
        let lower = header.lowercased()
        let hasViewport = lower.contains("name=\"viewport\"") || lower.contains("name='viewport'") || lower.contains("name=viewport")
        if hasViewport { return raw }
        let injectedMeta = "<meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
        if let headRange = header.range(of: "<head\\b[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            var copy = raw
            copy.insert(contentsOf: injectedMeta, at: headRange.upperBound)
            return copy
        }
        if lower.contains("<html"),
           let htmlRange = header.range(of: "<html\\b[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            var copy = raw
            copy.insert(contentsOf: "<head>\(injectedMeta)</head>", at: htmlRange.upperBound)
            return copy
        }
        return """
        <!doctype html>
        <html>
        <head>\(injectedMeta)</head>
        <body>
        \(raw)
        </body>
        </html>
        """
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(mode: mode, dark: dark, openExternalURL: openExternalURL, onStoryShareImage: onStoryShareImage)
    }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateNSView(_ webView: WKWebView, context: Context) { updateWebView(webView, context: context) }
    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) { dismantle(webView, coordinator: coordinator) }
    #else
    func makeUIView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateUIView(_ webView: WKWebView, context: Context) { updateWebView(webView, context: context) }
    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) { dismantle(webView, coordinator: coordinator) }
    #endif

    private func makeWebView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        if case .markdown = mode {
            configuration.userContentController.add(context.coordinator, name: "doc")
        }
        if isStory {
            configuration.userContentController.add(context.coordinator, name: "story")
            #if os(iOS)
            configuration.allowsInlineMediaPlayback = true
            configuration.mediaTypesRequiringUserActionForPlayback = []
            #endif
        }
        let web = WKWebView(frame: .zero, configuration: configuration)
        configureAppearance(web)
        web.navigationDelegate = context.coordinator
        context.coordinator.webView = web
        context.coordinator.loadInitialContent()
        return web
    }

    private func updateWebView(_ web: WKWebView, context: Context) {
        configureAppearance(web)
        context.coordinator.openExternalURL = openExternalURL
        context.coordinator.onStoryShareImage = onStoryShareImage
        context.coordinator.update(mode: mode, dark: dark)
    }

    private func configureAppearance(_ web: WKWebView) {
        #if os(iOS)
        web.overrideUserInterfaceStyle = dark ? .dark : .light
        if isStory {
            let charcoal = UIColor(red: 17 / 255.0, green: 17 / 255.0, blue: 16 / 255.0, alpha: 1)
            web.isOpaque = false
            web.backgroundColor = charcoal
            web.scrollView.backgroundColor = charcoal
            web.underPageBackgroundColor = charcoal
            web.scrollView.bounces = false
            web.scrollView.contentInsetAdjustmentBehavior = .never
        } else if case .markdown = mode {
            let canvas = UIColor(white: dark ? 22 / 255.0 : 250 / 255.0, alpha: 1)
            web.backgroundColor = canvas
            web.scrollView.backgroundColor = canvas
            web.underPageBackgroundColor = canvas
        }
        #else
        web.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        if isStory {
            web.underPageBackgroundColor = NSColor(red: 17 / 255.0, green: 17 / 255.0, blue: 16 / 255.0, alpha: 1)
        } else if case .markdown = mode {
            web.underPageBackgroundColor = NSColor(white: dark ? 22 / 255.0 : 250 / 255.0, alpha: 1)
        }
        #endif
    }

    private static func dismantle(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.webView = nil
        web.navigationDelegate = nil
        web.configuration.userContentController.removeScriptMessageHandler(forName: "doc")
        web.configuration.userContentController.removeScriptMessageHandler(forName: "story")
        web.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        weak var webView: WKWebView?
        private var mode: Mode
        private var dark: Bool
        var openExternalURL: (URL) -> Void
        var onStoryShareImage: ((String, Data) -> Void)?
        private var resourceDirectory: URL?
        private var markdownReady = false
        private var lastRenderedMarkdown: String?
        private var lastRenderedDark: Bool?

        init(
            mode: Mode,
            dark: Bool,
            openExternalURL: @escaping (URL) -> Void,
            onStoryShareImage: ((String, Data) -> Void)? = nil
        ) {
            self.mode = mode
            self.dark = dark
            self.openExternalURL = openExternalURL
            self.onStoryShareImage = onStoryShareImage
        }

        func loadInitialContent() {
            guard let webView else { return }
            markdownReady = false
            lastRenderedMarkdown = nil
            lastRenderedDark = nil
            switch mode {
            case .html(let html):
                resourceDirectory = nil
                webView.loadHTMLString(html, baseURL: URL(string: "about:blank"))
            case .markdown:
                if let url = Bundle.main.url(forResource: "markdown-document", withExtension: "html", subdirectory: "Web") {
                    let directory = url.deletingLastPathComponent()
                    resourceDirectory = directory
                    webView.loadFileURL(url, allowingReadAccessTo: directory)
                }
            }
        }

        func update(mode nextMode: Mode, dark nextDark: Bool) {
            let previousMode = mode
            mode = nextMode
            dark = nextDark
            switch (previousMode, nextMode) {
            case (.html(let oldHTML), .html(let newHTML)):
                if oldHTML != newHTML {
                    loadInitialContent()
                }
            case (.markdown, .markdown):
                flushMarkdownIfReady()
            default:
                loadInitialContent()
            }
        }

        private func flushMarkdownIfReady() {
            guard markdownReady, let webView, case .markdown(let markdown) = mode else { return }
            guard lastRenderedMarkdown != markdown || lastRenderedDark != dark else { return }
            lastRenderedMarkdown = markdown
            lastRenderedDark = dark
            webView.callAsyncJavaScript(
                "if (window.MoMoMarkdownDocument) window.MoMoMarkdownDocument.render({ markdown: markdown, dark: dark });",
                arguments: ["markdown": markdown, "dark": dark],
                in: nil,
                in: .page,
                completionHandler: nil
            )
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.webView === webView, message.frameInfo.isMainFrame,
                  let body = message.body as? [String: Any],
                  let type = body["type"] as? String else { return }
            if message.name == "story" {
                if type == "shareImage",
                   let dataURL = body["dataURL"] as? String,
                   let data = Self.decodeImageDataURL(dataURL) {
                    let rawName = (body["filename"] as? String)?
                        .replacingOccurrences(of: "/", with: "-")
                        .replacingOccurrences(of: ":", with: "-")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let filename = (rawName?.isEmpty == false) ? rawName! : "MoMo-Weekly.png"
                    onStoryShareImage?(filename, data)
                }
                return
            }
            switch type {
            case "ready":
                markdownReady = true
                flushMarkdownIfReady()
            case "link":
                if let raw = body["value"] as? String, let url = URL(string: raw) {
                    forwardExternalLinkIfSafe(url)
                }
            default:
                break
            }
        }

        private static func decodeImageDataURL(_ dataURL: String) -> Data? {
            let prefixes = ["data:image/png;base64,", "data:image/jpeg;base64,"]
            guard let prefix = prefixes.first(where: { dataURL.hasPrefix($0) }) else { return nil }
            let encoded = String(dataURL.dropFirst(prefix.count))
            guard !encoded.isEmpty, encoded.count <= 14_000_000 else { return nil }
            return Data(base64Encoded: encoded, options: .ignoreUnknownCharacters)
        }

        private func forwardExternalLinkIfSafe(_ url: URL) {
            switch url.scheme?.lowercased() {
            case "https", "http":
                if url.host != nil { openExternalURL(url) }
            case "momoagent":
                if url.host == "source" { openExternalURL(url) }
            default:
                break
            }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let scheme = url.scheme?.lowercased() ?? ""
            switch mode {
            case .html:
                if scheme == "about" || scheme == "blob" {
                    decisionHandler(.allow)
                    return
                }
                if navigationAction.navigationType == .linkActivated || navigationAction.targetFrame == nil {
                    forwardExternalLinkIfSafe(url)
                }
                decisionHandler(.cancel)
            case .markdown:
                let isBundledDoc = url.isFileURL && url.deletingLastPathComponent() == resourceDirectory && navigationAction.navigationType == .other
                if isBundledDoc {
                    decisionHandler(.allow)
                } else {
                    if navigationAction.navigationType == .linkActivated {
                        forwardExternalLinkIfSafe(url)
                    }
                    decisionHandler(.cancel)
                }
            }
        }
    }
}

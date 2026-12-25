import AppKit
import CoreGraphics
import Foundation
import ImageIO
import MoMoAgentClient
import SwiftUI
import UniformTypeIdentifiers

@main
@MainActor
struct DesktopComposerAttachmentChecks {
    final class KeyPanel: NSPanel {
        static weak var simulatedKeyPanel: KeyPanel?
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { super.isKeyWindow || Self.simulatedKeyPanel === self }
        override func makeKey() { super.makeKey(); Self.simulatedKeyPanel = self }
        override func makeKeyAndOrderFront(_ sender: Any?) { super.makeKeyAndOrderFront(sender); Self.simulatedKeyPanel = self }
        override func close() { if Self.simulatedKeyPanel === self { Self.simulatedKeyPanel = nil }; super.close() }
    }

    final class FakeDraggingInfo: NSObject, NSDraggingInfo {
        let pasteboard: NSPasteboard
        let destinationWindow: NSWindow

        init(pasteboard: NSPasteboard, destinationWindow: NSWindow) {
            self.pasteboard = pasteboard
            self.destinationWindow = destinationWindow
        }

        var draggingDestinationWindow: NSWindow? { destinationWindow }
        var draggingSourceOperationMask: NSDragOperation { [.copy, .generic] }
        var draggingLocation: NSPoint { NSPoint(x: 40, y: 20) }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        var draggingPasteboard: NSPasteboard { pasteboard }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        var draggingFormation: NSDraggingFormation { get { .default } set {} }
        var animatesToDestination: Bool { get { false } set {} }
        var numberOfValidItemsForDrop: Int { get { 1 } set {} }
        func enumerateDraggingItems(
            options enumOpts: NSDraggingItemEnumerationOptions,
            for view: NSView?,
            classes classArray: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any],
            using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func resetSpringLoading() {}
    }

    final class FakeFilePromiseReceiver: NSFilePromiseReceiver, @unchecked Sendable {
        enum Behavior: Sendable {
            case write(filename: String, data: Data)
            case fail
            case hang
        }
        private let stubbedNames: [String]
        private let behavior: Behavior

        init(fileNames: [String], behavior: Behavior) {
            self.stubbedNames = fileNames
            self.behavior = behavior
            super.init()
        }

        required init?(pasteboardPropertyList propertyList: Any, ofType type: NSPasteboard.PasteboardType) {
            self.stubbedNames = []
            self.behavior = .fail
            super.init(pasteboardPropertyList: propertyList, ofType: type)
        }

        override var fileNames: [String] { stubbedNames }

        override func receivePromisedFiles(
            atDestination destinationDir: URL,
            options: [AnyHashable: Any] = [:],
            operationQueue: OperationQueue,
            reader: @escaping (URL, (any Error)?) -> Void
        ) {
            let behavior = self.behavior
            operationQueue.addOperation {
                switch behavior {
                case .write(let filename, let data):
                    let target = destinationDir.appendingPathComponent(filename)
                    do {
                        try data.write(to: target, options: .atomic)
                        reader(target, nil)
                    } catch {
                        reader(target, error)
                    }
                case .fail:
                    reader(destinationDir.appendingPathComponent("missing.png"), NSError(domain: "TestPromise", code: 1))
                case .hang:
                    break
                }
            }
        }
    }

    final class DummyPromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
        func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { "x.png" }
        func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) { completionHandler(nil) }
    }

    final class EmptyThenTiffProvider: NSObject, NSPasteboardItemDataProvider {
        let tiffData: Data
        init(tiffData: Data) { self.tiffData = tiffData }
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            if type == .png {
                item.setData(Data(), forType: .png)
            } else if type == .tiff {
                item.setData(tiffData, forType: .tiff)
            }
        }
    }

    static var checks = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
        checks += 1
    }

    static func makeImageData(type: UTType, width: Int = 8, height: Int = 8) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: 0.15, green: 0.55, blue: 0.85, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cg = ctx.makeImage()!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, nil)
        check(CGImageDestinationFinalize(dest), "CGImageDestinationFinalize must succeed for \(type.identifier)")
        return out as Data
    }

    static func pump(_ seconds: TimeInterval = 0.08) {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while Date() < deadline,
              let event = NSApp.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
    }

    static func waitUntil(_ timeout: TimeInterval = 3.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if predicate() { return true }
            pump(0.02)
        }
        return predicate()
    }

    static func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    @Observable final class HarnessState {
        var text = ""
        var other = ""
        var isTargeted = false
        var pastePerformCount = 0
        var pasteCheckOnlyCount = 0
        var droppedPayloads: [MacAttachmentDropPayload] = []
        var canPaste = false
        var disabled = false
    }

    struct HarnessView: View {
        @Bindable var state: HarnessState
        var body: some View {
            VStack(spacing: 12) {
                VStack {
                    ComposerReturnKeyHandler(
                        send: {},
                        onPaste: { perform in
                            guard state.canPaste else { return false }
                            if perform {
                                state.pastePerformCount += 1
                            } else {
                                state.pasteCheckOnlyCount += 1
                            }
                            return true
                        }
                    ) {
                        TextField("Message", text: $state.text, axis: .vertical)
                            .lineLimit(1...5)
                            .textFieldStyle(.plain)
                    }
                    .padding(12)
                }
                .frame(width: 300, height: 64)
                .overlay {
                    MacComposerDropOverlay(isTargeted: $state.isTargeted) { payload in
                        state.droppedPayloads.append(payload)
                    }
                }
                .disabled(state.disabled)

                TextField("Other", text: $state.other)
                    .frame(width: 300)
            }
            .padding(16)
        }
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()

        let pngData = makeImageData(type: .png)
        let tiffData = makeImageData(type: .tiff)
        let jpegData = makeImageData(type: .jpeg)

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-composer-att-checks-\(UUID().uuidString.lowercased())", isDirectory: true)
        try! FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let pngFile = tempRoot.appendingPathComponent("screenshot.png")
        let tiffFile = tempRoot.appendingPathComponent("diagram.tiff")
        let extensionlessImg = tempRoot.appendingPathComponent("wechat_cached_img")
        let dynamicUTIImg = tempRoot.appendingPathComponent("cached_photo.wechatpic")
        let symlinkImg = tempRoot.appendingPathComponent("alias_shot.png")
        let subfolder = tempRoot.appendingPathComponent("folder", isDirectory: true)
        try! pngData.write(to: pngFile)
        try! tiffData.write(to: tiffFile)
        try! pngData.write(to: extensionlessImg)
        try! pngData.write(to: dynamicUTIImg)
        try! FileManager.default.createSymbolicLink(at: symlinkImg, withDestinationURL: pngFile)
        try! FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)

        // 1. ClientAttachmentImporter: file-reference URL, symlink, extensionless & dynamic-UTI images, TIFF, filename sanitization
        let fileRefURL = (pngFile as NSURL).fileReferenceURL()!
        let fromRef = try! ClientAttachmentImporter.file(fileRefURL)
        check(fromRef.kind == .image && fromRef.mediaType == "image/png" && fromRef.name == "screenshot.png",
              "File-reference URL must resolve filename and PNG media type: \(fromRef.name) \(fromRef.mediaType)")
        try! AgentAttachment.validate([fromRef])

        let fromSymlink = try! ClientAttachmentImporter.file(symlinkImg)
        check(fromSymlink.kind == .image && fromSymlink.name == "alias_shot.png" && fromSymlink.data == pngData,
              "Symlink to PNG must resolve and preserve alias filename: \(fromSymlink.name)")
        try! AgentAttachment.validate([fromSymlink])

        let fromExtensionless = try! ClientAttachmentImporter.file(extensionlessImg)
        check(fromExtensionless.kind == .image && fromExtensionless.mediaType == "image/png" && fromExtensionless.name == "wechat_cached_img.png",
              "Extensionless PNG file must be detected via CGImageSource: \(fromExtensionless.name)")
        try! AgentAttachment.validate([fromExtensionless])

        let fromDynamicUTI = try! ClientAttachmentImporter.file(dynamicUTIImg)
        check(fromDynamicUTI.kind == .image && fromDynamicUTI.mediaType == "image/png" && fromDynamicUTI.name == "cached_photo.png",
              "Dynamic-UTI PNG file (.wechatpic) must be detected and given valid image extension: \(fromDynamicUTI.name)")
        try! AgentAttachment.validate([fromDynamicUTI])

        let fromTiff = try! ClientAttachmentImporter.file(tiffFile)
        check(fromTiff.kind == .image && (fromTiff.mediaType == "image/png" || fromTiff.mediaType == "image/jpeg") && !fromTiff.name.hasSuffix(".tiff"),
              "TIFF image must transcode cleanly to a supported format: \(fromTiff.name) \(fromTiff.mediaType)")
        try! AgentAttachment.validate([fromTiff])

        for trickyName in [
            String(repeating: "图", count: 120) + "\n.png",
            "Slide\u{2028}1\u{2029}2\u{000B}3.png",
            "v1." + String(repeating: "a", count: 300),
            "..",
            ".",
            "view.php",
            "avatar.html",
        ] {
            let att = try! ClientAttachmentImporter.image(pngData, name: trickyName)
            check(att.name.utf8.count <= 256 && att.name.hasSuffix(".png") && !att.name.contains(where: \.isNewline),
                  "Sanitized image name must pass validation for \(trickyName.debugDescription): got \(att.name.debugDescription)")
            try! AgentAttachment.validate([att])
        }

        // 2. MacComposerPasteboard: PNG preferred over TIFF, empty PNG falls back to TIFF, AVIF registered
        let pbScreenshot = NSPasteboard.withUniqueName()
        pbScreenshot.clearContents()
        let shotItem = NSPasteboardItem()
        shotItem.setData(tiffData, forType: .tiff)
        shotItem.setData(pngData, forType: .png)
        pbScreenshot.writeObjects([shotItem])
        check(MacComposerPasteboard.hasAttachablePaste(in: pbScreenshot), "Screenshot pasteboard must be attachable")
        if case .rawImages(let imgs) = MacComposerPasteboard.extractForPaste(from: pbScreenshot) {
            check(imgs.count == 1 && imgs[0].data == pngData, "Screenshot paste must prefer native PNG over uncompressed TIFF")
        } else {
            check(false, "Screenshot paste must extract .rawImages")
        }

        let pbFallback = NSPasteboard.withUniqueName()
        pbFallback.clearContents()
        let emptyPngProvider = EmptyThenTiffProvider(tiffData: tiffData)
        let fallbackItem = NSPasteboardItem()
        fallbackItem.setDataProvider(emptyPngProvider, forTypes: [.png, .tiff])
        pbFallback.writeObjects([fallbackItem])
        if case .rawImages(let imgs) = MacComposerPasteboard.extractForPaste(from: pbFallback) {
            check(imgs.count == 1 && imgs[0].data == tiffData, "Empty lazy PNG must fall back to non-empty TIFF on same item")
        } else {
            check(false, "Empty PNG + valid TIFF must extract .rawImages")
        }

        // 3. Finder file copy + symlink deduplication
        let pbFinder = NSPasteboard.withUniqueName()
        pbFinder.clearContents()
        let finderItem = NSPasteboardItem()
        finderItem.setString(pngFile.absoluteString, forType: .fileURL)
        finderItem.setString("screenshot.png", forType: .string)
        finderItem.setData(tiffData, forType: .tiff)
        let symlinkItem = NSPasteboardItem()
        symlinkItem.setString(symlinkImg.absoluteString, forType: .fileURL)
        pbFinder.writeObjects([finderItem, symlinkItem])
        check(MacComposerPasteboard.hasAttachablePaste(in: pbFinder), "Finder file copy must be attachable despite filename string")
        if case .files(let urls) = MacComposerPasteboard.extractForPaste(from: pbFinder) {
            check(urls.count == 1 && urls[0].lastPathComponent == "screenshot.png",
                  "Finder paste must return deduplicated file URL, not icon TIFF")
        } else {
            check(false, "Finder paste must return .files")
        }

        // 4. Directory-only fileURL rejected on drop & falls through on paste
        let pbDir = NSPasteboard.withUniqueName()
        pbDir.clearContents()
        let dirItem = NSPasteboardItem()
        dirItem.setString(subfolder.absoluteString, forType: .fileURL)
        dirItem.setString("folder", forType: .string)
        pbDir.writeObjects([dirItem])
        check(!MacComposerPasteboard.canAcceptDrop(from: pbDir), "Directory-only drag must be rejected")
        check(!MacComposerPasteboard.hasAttachablePaste(in: pbDir), "Directory-only paste must fall through to text paste")

        // 5. Excel / Numbers cell copy vs Safari/Chrome image drag
        let pbCells = NSPasteboard.withUniqueName()
        pbCells.clearContents()
        let cellItem = NSPasteboardItem()
        cellItem.setString("Q1\t1200\nQ2\t1500", forType: .string)
        cellItem.setData(pngData, forType: .png)
        pbCells.writeObjects([cellItem])
        check(!MacComposerPasteboard.hasAttachablePaste(in: pbCells), "Spreadsheet cell copy with meaningful text must paste as text")
        check(MacComposerPasteboard.extractForPaste(from: pbCells) == nil, "Paste extraction must return nil when meaningful text is present")
        check(MacComposerPasteboard.canAcceptDrop(from: pbCells), "Dragging image with accompanying text/URL must still be accepted")
        if case .rawImages(let imgs) = MacComposerPasteboard.extractForDrop(from: pbCells) {
            check(imgs.count == 1 && imgs[0].data == pngData, "Drop extraction must extract image even if URL/text is also present")
        } else {
            check(false, "Drop extraction with PNG + string must extract .rawImages")
        }

        // 6. Apple Notes U+FFFC + JPEG, valid RTFD image, and non-image RTFD rejection
        let pbNotes = NSPasteboard.withUniqueName()
        pbNotes.clearContents()
        let notesItem = NSPasteboardItem()
        notesItem.setString(" \u{FFFC}\n", forType: .string)
        notesItem.setData(jpegData, forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier))
        pbNotes.writeObjects([notesItem])
        check(MacComposerPasteboard.hasAttachablePaste(in: pbNotes), "Apple Notes U+FFFC + JPEG must be recognized as image paste")
        if case .rawImages(let imgs) = MacComposerPasteboard.extractForPaste(from: pbNotes) {
            check(imgs.count == 1 && imgs[0].data == jpegData, "Notes paste must preserve native JPEG bytes")
        } else {
            check(false, "Notes paste must extract .rawImages")
        }

        let imgWrapper = FileWrapper(regularFileWithContents: pngData)
        imgWrapper.preferredFilename = "note-sketch.png"
        let rtfdData = NSAttributedString(attachment: NSTextAttachment(fileWrapper: imgWrapper))
            .rtfd(from: NSRange(location: 0, length: 1), documentAttributes: [:])!
        let pbRTFD = NSPasteboard.withUniqueName()
        pbRTFD.clearContents()
        let rtfdItem = NSPasteboardItem()
        rtfdItem.setString("\u{FFFC}", forType: .string)
        rtfdItem.setData(rtfdData, forType: .rtfd)
        pbRTFD.writeObjects([rtfdItem])
        check(MacComposerPasteboard.hasAttachablePaste(in: pbRTFD), "RTFD image attachment must be attachable")
        if case .rawImages(let imgs) = MacComposerPasteboard.extractForPaste(from: pbRTFD) {
            check(imgs.count == 1 && imgs[0].data == pngData && imgs[0].suggestedName == "note-sketch.png",
                  "RTFD paste must extract embedded image and preferred filename")
        } else {
            check(false, "RTFD paste must extract .rawImages")
        }

        let txtWrapper = FileWrapper(regularFileWithContents: Data("hello plain text".utf8))
        txtWrapper.preferredFilename = "notes.txt"
        let nonImgRTFD = NSAttributedString(attachment: NSTextAttachment(fileWrapper: txtWrapper))
            .rtfd(from: NSRange(location: 0, length: 1), documentAttributes: [:])!
        let pbNonImgRTFD = NSPasteboard.withUniqueName()
        pbNonImgRTFD.clearContents()
        let nonImgRTFDItem = NSPasteboardItem()
        nonImgRTFDItem.setString("\u{FFFC}", forType: .string)
        nonImgRTFDItem.setData(nonImgRTFD, forType: .rtfd)
        pbNonImgRTFD.writeObjects([nonImgRTFDItem])
        check(!MacComposerPasteboard.hasAttachablePaste(in: pbNonImgRTFD),
              "Non-image RTFD attachment (.txt) must NOT be claimed as an image")

        // 7. End-to-end NSFilePromiseReceiver delivery, multi-file failure (no 30s hang), timeout hadError, and discard cleanup
        let pbPromise = NSPasteboard.withUniqueName()
        pbPromise.clearContents()
        let dummyPromiseDelegate = DummyPromiseDelegate()
        let realProvider = NSFilePromiseProvider(fileType: UTType.png.identifier, delegate: dummyPromiseDelegate)
        pbPromise.writeObjects([realProvider])
        check(MacComposerPasteboard.canAcceptDrop(from: pbPromise), "Real NSFilePromiseProvider pasteboard must be accepted on drop")

        let okReceiver = FakeFilePromiseReceiver(fileNames: ["promised_photo.png"], behavior: .write(filename: "promised_photo.png", data: pngData))
        let okBatch = MacComposerPasteboard.startReceivingPromises([okReceiver], fallbackImages: [])!
        var resolvedURLs: [URL] = []
        var receivedError = false
        var done = false
        Task { @MainActor in
            let result = await okBatch.receive()
            resolvedURLs = result.urls
            receivedError = result.hadError
            done = true
        }
        check(waitUntil(3.0) { done }, "Promised PNG batch must resolve promptly")
        check(!receivedError && resolvedURLs.count == 1 && resolvedURLs[0].lastPathComponent == "promised_photo.png",
              "Promised PNG must write expected file: \(resolvedURLs)")
        let importedPromise = try! ClientAttachmentImporter.file(resolvedURLs[0])
        check(importedPromise.kind == .image && importedPromise.data == pngData, "Imported promised PNG must match bytes")
        try? FileManager.default.removeItem(at: okBatch.tempDirectory)

        // Multi-file receiver failing with a single error must complete immediately with hadError = true (no 30s hang)
        let failReceiver = FakeFilePromiseReceiver(fileNames: ["a.png", "b.png"], behavior: .fail)
        let failBatch = MacComposerPasteboard.startReceivingPromises([failReceiver], fallbackImages: [MacAttachmentRawImage(data: pngData, suggestedName: "fallback.png")])!
        var failHadError = false
        var failDone = false
        Task { @MainActor in
            let result = await failBatch.receive()
            failHadError = result.hadError && result.urls.isEmpty
            try? FileManager.default.removeItem(at: failBatch.tempDirectory)
            failDone = true
        }
        check(waitUntil(2.0) { failDone }, "Errored multi-file promise must finish immediately without waiting 30s")
        check(failHadError && failBatch.fallbackImages.count == 1, "Errored promise must set hadError = true and preserve fallbackImages")

        // Stalled promise hitting timeout must complete with hadError = true (no silent drop)
        let hangReceiver = FakeFilePromiseReceiver(fileNames: ["slow_icloud.heic"], behavior: .hang)
        let timeoutBatch = MacComposerPasteboard.startReceivingPromises([hangReceiver], fallbackImages: [], timeoutSeconds: 0.15)!
        var timedOutWithError = false
        var timeoutDone = false
        Task { @MainActor in
            let result = await timeoutBatch.receive()
            timedOutWithError = result.hadError && result.urls.isEmpty
            try? FileManager.default.removeItem(at: timeoutBatch.tempDirectory)
            timeoutDone = true
        }
        check(waitUntil(2.0) { timeoutDone }, "Stalled promise must hit configured timeout")
        check(timedOutWithError, "Timed-out promise must report hadError = true")

        // MacComposerDropBridge: owner isolation + unowned deliver() discards promised tempDirectory
        let bridge = MacComposerDropBridge()
        let ownerA = UUID()
        let ownerB = UUID()
        var ownerBCount = 0
        bridge.register(owner: ownerA) { _ in check(false, "Stale ownerA must not fire after ownerB registers") }
        bridge.register(owner: ownerB) { _ in ownerBCount += 1 }
        bridge.unregister(owner: ownerA)
        bridge.deliver(.files([pngFile]))
        check(ownerBCount == 1, "Unregistering stale ownerA must not clobber active ownerB")
        bridge.unregister(owner: ownerB)

        let discardReceiver = FakeFilePromiseReceiver(fileNames: ["discard_me.png"], behavior: .write(filename: "discard_me.png", data: pngData))
        let discardBatch = MacComposerPasteboard.startReceivingPromises([discardReceiver], fallbackImages: [])!
        let discardTempDir = discardBatch.tempDirectory
        check(FileManager.default.fileExists(atPath: discardTempDir.path), "Promise tempDir must exist before discard")
        bridge.deliver(.promisedFiles(discardBatch))
        check(waitUntil(3.0) { !FileManager.default.fileExists(atPath: discardTempDir.path) },
              "Unowned bridge.deliver must discard and clean up tempDirectory")

        // 8. Live AppKit view hierarchy: overlay z-order, hitTest -> nil, AVIF & promise types, .disabled(true) enforcement
        let state = HarnessState()
        let window = KeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 200),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: HarnessView(state: state))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        pump()
        window.makeKey()

        let allViews = descendants(of: hosting)
        let fields = allViews.compactMap { $0 as? NSTextField }
        let msgField = fields.first { $0.placeholderString == "Message" }!
        let otherField = fields.first { $0.placeholderString == "Other" }!
        let dropView = allViews.compactMap { $0 as? MacComposerDropNSView }.first!

        check(window.makeFirstResponder(msgField), "Composer field must accept focus")
        pump()
        let editor = window.firstResponder as! NSTextView
        check(msgField.currentEditor() === editor, "Focused composer field must own field editor")

        let subviews = hosting.subviews
        let fieldHostIdx = subviews.firstIndex { descendants(of: $0).contains { $0 === msgField } }!
        let dropHostIdx = subviews.firstIndex { descendants(of: $0).contains { $0 === dropView } }!
        check(dropHostIdx > fieldHostIdx, "Drop overlay (\(dropHostIdx)) must sit in front of TextField (\(fieldHostIdx))")

        check(dropView.hitTest(NSPoint(x: 20, y: 20)) == nil, "Drop overlay hitTest must return nil")
        let registered = Set(dropView.registeredDraggedTypes)
        check(registered.contains(.fileURL) && registered.contains(.png) && registered.contains(.tiff)
              && registered.contains(NSPasteboard.PasteboardType("public.avif")),
              "Drop overlay must register fileURL, png, tiff, and public.avif")
        check(!registered.contains(.string) && !registered.contains(.rtf) && !registered.contains(.html),
              "Drop overlay must NOT register plain text/RTF/HTML")
        for promiseType in NSFilePromiseReceiver.readableDraggedTypes {
            check(registered.contains(NSPasteboard.PasteboardType(promiseType)),
                  "Drop overlay must register NSFilePromiseReceiver type \(promiseType)")
        }

        let pbPlainText = NSPasteboard.withUniqueName()
        pbPlainText.clearContents()
        pbPlainText.setString("just text", forType: .string)
        let plainDrag = FakeDraggingInfo(pasteboard: pbPlainText, destinationWindow: window)
        check(dropView.draggingEntered(plainDrag) == [] && !state.isTargeted, "Plain-text drag must be rejected")

        let imgDrag = FakeDraggingInfo(pasteboard: pbScreenshot, destinationWindow: window)
        check(dropView.draggingEntered(imgDrag) == .copy && state.isTargeted, "Image drag must return .copy and target")
        dropView.draggingExited(imgDrag)
        check(!state.isTargeted, "draggingExited must reset isTargeted")
        check(dropView.draggingEntered(imgDrag) == .copy && dropView.performDragOperation(imgDrag),
              "PNG drag performDragOperation must succeed")
        check(!state.isTargeted && state.droppedPayloads.count == 1, "PNG drag must deliver payload and clear target")

        let fileDrag = FakeDraggingInfo(pasteboard: pbFinder, destinationWindow: window)
        check(dropView.draggingEntered(fileDrag) == .copy && dropView.performDragOperation(fileDrag),
              "Finder file drag must succeed")
        check(state.droppedPayloads.count == 2, "Finder file drag must append payload")

        // Verify .disabled(true) disables MacComposerDropOverlay & clears targeted state safely
        check(dropView.draggingEntered(imgDrag) == .copy && state.isTargeted, "Target must activate before disable")
        state.disabled = true
        pump()
        check(dropView.registeredDraggedTypes.isEmpty, "Disabled drop overlay must unregister dragged types")
        check(dropView.draggingEntered(imgDrag) == [], "Disabled drop overlay must reject drag")
        check(!state.isTargeted, "Disabling mid-drag must reset isTargeted cleanly")
        state.disabled = false
        pump()
        check(!dropView.registeredDraggedTypes.isEmpty, "Re-enabling drop overlay must re-register dragged types")

        // 9. Live AppKit Cmd+V (QWERTY + non-Latin), repeat, IME marked text, Edit -> Paste registry, other field, unfocused, disabled
        func cmdVEvent(characters: String = "v", ignoring: String = "v", repeatKey: Bool = false) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: ignoring,
                isARepeat: repeatKey,
                keyCode: 9
            )!
        }

        check(window.makeFirstResponder(msgField), "Composer field must refocus")
        pump()
        state.canPaste = true
        app.sendEvent(cmdVEvent())
        pump()
        check(state.pastePerformCount == 1 && state.pasteCheckOnlyCount == 0, "Focused Cmd+V must perform paste once")

        // Non-Latin layout (e.g. Cyrillic: characters == "v", charactersIgnoringModifiers == "м")
        app.sendEvent(cmdVEvent(characters: "v", ignoring: "м"))
        pump()
        check(state.pastePerformCount == 2, "Non-Latin layout Cmd+V must perform paste")

        // Key repeat must consume without duplicating
        app.sendEvent(cmdVEvent(repeatKey: true))
        pump()
        check(state.pastePerformCount == 2 && state.pasteCheckOnlyCount == 1,
              "Repeated Cmd+V must consume without duplicating")

        // Edit -> Paste registry dispatch when window is key
        let prevPaste = state.pastePerformCount
        let registryFired = MacComposerPasteRegistry.performPasteInKeyWindow()
        check(registryFired == (NSApp.keyWindow === window), "Paste registry must match NSApp.keyWindow")
        if registryFired {
            check(state.pastePerformCount == prevPaste + 1, "Paste registry must invoke composer paste")
        }

        // Plain text pass-through
        let beforePlain = state.pastePerformCount
        state.canPaste = false
        app.sendEvent(cmdVEvent())
        pump()
        check(state.pastePerformCount == beforePlain, "Plain text Cmd+V must not trigger image paste")

        // Other text field focused -> NEVER steal Cmd+V
        state.canPaste = true
        check(window.makeFirstResponder(otherField), "Other field must accept focus")
        pump()
        app.sendEvent(cmdVEvent())
        pump()
        check(state.pastePerformCount == beforePlain, "Other text field must never have Cmd+V stolen")

        // Unfocused key chat window -> attaches image
        check(window.makeFirstResponder(nil), "Must clear firstResponder")
        pump()
        app.sendEvent(cmdVEvent())
        pump()
        check(state.pastePerformCount == beforePlain + 1, "Unfocused key chat window Cmd+V must attach image")

        // Disabled composer -> must NOT intercept Cmd+V
        state.disabled = true
        pump()
        app.sendEvent(cmdVEvent())
        pump()
        check(state.pastePerformCount == beforePlain + 1, "Disabled composer must not accept Cmd+V paste")
        state.disabled = false
        pump()

        // 10. RemoteTaskStore.addAttachmentsAsync + 9-attachment cap end-to-end
        let storeFile = tempRoot.appendingPathComponent("store-journal.json")
        let connection = AgentConnection(
            workspaceID: UUID(),
            assistantID: UUID(),
            instanceID: UUID(),
            baseURL: URL(string: "https://composer-check.invalid")!
        )
        let client = try! AgentClient(
            baseURL: connection.baseURL,
            credential: "fixture-token",
            assistantID: connection.assistantID
        )
        let store = try! RemoteTaskStore(file: storeFile, connection: connection, client: client)
        let sampleAtts = (0..<AgentAttachment.maxAttachmentCount).map { idx in
            try! ClientAttachmentImporter.image(pngData, name: "img-\(idx).png")
        }
        var storeDone = false
        var overflowRejected = false
        Task { @MainActor in
            try! await store.addAttachmentsAsync(Array(sampleAtts.prefix(5)))
            try! await store.addAttachmentsAsync(Array(sampleAtts.suffix(4)))
            do {
                let extra = try ClientAttachmentImporter.image(pngData, name: "overflow.png")
                try await store.addAttachmentsAsync([extra])
            } catch AttachmentError.invalid {
                overflowRejected = true
            } catch {}
            storeDone = true
        }
        check(waitUntil(3.0) { storeDone }, "RemoteTaskStore.addAttachmentsAsync must complete promptly")
        check(store.draftAttachments.count == AgentAttachment.maxAttachmentCount && overflowRejected,
              "RemoteTaskStore must persist 9 image attachments and reject the 10th")

        print("PASS: DesktopComposerAttachmentChecks (\(checks) assertions)")
    }
}

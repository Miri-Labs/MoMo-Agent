import SwiftUI
#if os(macOS)
import AppKit
import ImageIO
import Observation
import UniformTypeIdentifiers

/// Dispatches menu-bar Edit -> Paste into the active composer in the key window before falling back to `NSText.paste(_:)`.
@MainActor
enum MacComposerPasteRegistry {
    private final class WeakBox {
        weak var value: ComposerReturnKeyProbe.Coordinator?
        init(_ value: ComposerReturnKeyProbe.Coordinator) { self.value = value }
    }
    private static var coordinators: [WeakBox] = []

    fileprivate static func register(_ coordinator: ComposerReturnKeyProbe.Coordinator) {
        coordinators.removeAll { $0.value == nil || $0.value === coordinator }
        coordinators.append(WeakBox(coordinator))
    }

    fileprivate static func unregister(_ coordinator: ComposerReturnKeyProbe.Coordinator) {
        coordinators.removeAll { $0.value == nil || $0.value === coordinator }
    }

    @discardableResult
    static func performPasteInKeyWindow() -> Bool {
        coordinators.removeAll { $0.value == nil }
        guard let keyWindow = NSApp.keyWindow else { return false }
        for box in coordinators {
            if let coordinator = box.value,
               coordinator.probe?.window === keyWindow,
               coordinator.handlePasteAction(in: keyWindow, isRepeat: false) {
                return true
            }
        }
        return false
    }
}

/// Zero-overhead Return / Shift+Return / Cmd+V key interceptor that attaches an invisible NSView probe
/// instead of wrapping SwiftUI's TextField inside a nested NSHostingController (eliminating double layout on every keystroke).
struct ComposerReturnKeyHandler<Content: View>: View {
    var send: () -> Void
    var onCancel: (() -> Void)? = nil
    var onPaste: ((_ perform: Bool) -> Bool)? = nil
    var dropBridge: MacComposerDropBridge? = nil
    var onExternalDrop: ((MacAttachmentDropPayload) -> Void)? = nil
    @ViewBuilder var content: () -> Content
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        content()
            .background(
                ComposerReturnKeyProbe(
                    send: send,
                    onCancel: onCancel,
                    onPaste: onPaste,
                    dropBridge: dropBridge,
                    onExternalDrop: onExternalDrop,
                    isEnabled: isEnabled
                )
            )
    }
}

struct ComposerReturnKeyProbe: NSViewRepresentable {
    var send: () -> Void
    var onCancel: (() -> Void)? = nil
    var onPaste: ((_ perform: Bool) -> Bool)? = nil
    var dropBridge: MacComposerDropBridge? = nil
    var onExternalDrop: ((MacAttachmentDropPayload) -> Void)? = nil
    var isEnabled: Bool = true

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let probe = NSView(frame: .zero)
        let coordinator = context.coordinator
        coordinator.probe = probe
        sync(coordinator)
        MacComposerPasteRegistry.register(coordinator)
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak coordinator] event in
            let handled = MainActor.assumeIsolated {
                guard let coordinator else { return false }
                return coordinator.handle(event) == nil
            }
            return handled ? nil : event
        }
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.probe = nsView
        sync(context.coordinator)
    }

    private func sync(_ coordinator: Coordinator) {
        coordinator.send = send
        coordinator.onCancel = onCancel
        coordinator.onPaste = onPaste
        coordinator.isEnabled = isEnabled
        coordinator.syncDropBridge(dropBridge, handler: isEnabled ? onExternalDrop : nil)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor {
            NSEvent.removeMonitor(monitor)
        }
        MacComposerPasteRegistry.unregister(coordinator)
        coordinator.syncDropBridge(nil, handler: nil)
        coordinator.monitor = nil
        coordinator.probe = nil
        coordinator.send = {}
        coordinator.onCancel = nil
        coordinator.onPaste = nil
    }

    @MainActor final class Coordinator {
        let ownerID = UUID()
        weak var probe: NSView?
        var send: () -> Void = {}
        var onCancel: (() -> Void)?
        var onPaste: ((_ perform: Bool) -> Bool)?
        var isEnabled: Bool = true
        var monitor: Any?
        private weak var registeredBridge: MacComposerDropBridge?

        func syncDropBridge(_ bridge: MacComposerDropBridge?, handler: ((MacAttachmentDropPayload) -> Void)?) {
            if let old = registeredBridge, old !== bridge {
                old.unregister(owner: ownerID)
            }
            registeredBridge = bridge
            if let bridge, let handler {
                bridge.register(owner: ownerID, handler: handler)
            } else {
                bridge?.unregister(owner: ownerID)
            }
        }

        private func ownedFocusedEditor(in window: NSWindow, probe: NSView) -> NSTextView? {
            guard let editor = window.firstResponder as? NSTextView,
                  let field = editor.delegate as? NSTextField,
                  field.isEnabled, editor.isEditable,
                  field.currentEditor() === editor else { return nil }
            let probeRect = probe.convert(probe.bounds, to: nil).insetBy(dx: -12, dy: -12)
            let fieldRect = field.convert(field.bounds, to: nil)
            return probeRect.intersects(fieldRect) ? editor : nil
        }

        func handlePasteAction(in window: NSWindow, isRepeat: Bool) -> Bool {
            guard isEnabled, let onPaste,
                  let probe, !probe.isHiddenOrHasHiddenAncestor,
                  probe.window === window, window.isKeyWindow else { return false }
            if window.firstResponder is NSTextView {
                guard let owned = ownedFocusedEditor(in: window, probe: probe) else { return false }
                if !isRepeat, owned.hasMarkedText(), MacComposerPasteboard.hasAttachablePaste(in: .general) {
                    owned.unmarkText()
                }
                return onPaste(!isRepeat)
            }
            guard window.attachedSheet == nil, !(window.firstResponder is NSTextField) else { return false }
            return onPaste(!isRepeat)
        }

        func handle(_ event: NSEvent) -> NSEvent? {
            guard event.type == .keyDown,
                  let probe, !probe.isHiddenOrHasHiddenAncestor,
                  let window = probe.window, window.isKeyWindow, event.window === window else { return event }
            let modifiers = event.modifierFlags.intersection([.shift, .command, .option, .control])
            let isPasteShortcut = modifiers == .command
                && (event.characters?.lowercased() == "v" || event.charactersIgnoringModifiers?.lowercased() == "v")

            if isPasteShortcut, handlePasteAction(in: window, isRepeat: event.isARepeat) {
                return nil
            }

            guard let editor = ownedFocusedEditor(in: window, probe: probe) else { return event }
            if event.keyCode == 53, modifiers.isEmpty, !editor.hasMarkedText(), let onCancel {
                if !event.isARepeat { onCancel() }
                return nil
            }
            guard event.keyCode == 36 || event.keyCode == 76 else { return event }
            if modifiers == .command {
                return editor.hasMarkedText() || event.isARepeat ? nil : event
            }
            guard !editor.hasMarkedText() else { return event }
            if modifiers == .shift {
                editor.insertNewlineIgnoringFieldEditor(nil)
                return nil
            }
            guard modifiers.isEmpty else { return event }
            if !event.isARepeat { send() }
            return nil
        }
    }
}

struct MacAttachmentRawImage: Sendable {
    let data: Data
    let suggestedName: String?
}

struct MacPromisedFileBatch: Sendable {
    let tempDirectory: URL
    let expectedCount: Int
    let receive: @Sendable () async -> (urls: [URL], hadError: Bool)
    let fallbackImages: [MacAttachmentRawImage]
}

enum MacAttachmentDropPayload: Sendable {
    case files([URL])
    case rawImages([MacAttachmentRawImage])
    case promisedFiles(MacPromisedFileBatch)

    func discard() {
        guard case .promisedFiles(let batch) = self else { return }
        Task.detached(priority: .utility) {
            _ = await batch.receive()
            try? FileManager.default.removeItem(at: batch.tempDirectory)
        }
    }
}

/// Shared pasteboard and drag extraction for macOS attachments (Finder files, Photos/browser file promises,
/// screenshots, Preview/Safari/Chrome copied images, and Apple Notes/Mail RTFD inline images).
enum MacComposerPasteboard {
    private static let legacyFilenamesType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    private static let flatRTFDType = NSPasteboard.PasteboardType("com.apple.flat-rtfd")
    private static let urlNameType = NSPasteboard.PasteboardType("public.url-name")

    static let preferredImageTypes: [NSPasteboard.PasteboardType] = [
        .png,
        NSPasteboard.PasteboardType(UTType.jpeg.identifier),
        NSPasteboard.PasteboardType(UTType.heic.identifier),
        NSPasteboard.PasteboardType(UTType.heif.identifier),
        NSPasteboard.PasteboardType(UTType.webP.identifier),
        NSPasteboard.PasteboardType("public.avif"),
        NSPasteboard.PasteboardType(UTType.gif.identifier),
        .tiff,
        NSPasteboard.PasteboardType(UTType.bmp.identifier),
    ]

    /// Intentionally excludes `.string` / `.rtf` / `.html` so dragging plain text still drops into `NSTextField`.
    static let draggedTypes: [NSPasteboard.PasteboardType] = {
        var types: [NSPasteboard.PasteboardType] = [.fileURL, legacyFilenamesType]
        types.append(contentsOf: preferredImageTypes)
        types.append(NSPasteboard.PasteboardType(UTType.image.identifier))
        for raw in NSFilePromiseReceiver.readableDraggedTypes {
            let type = NSPasteboard.PasteboardType(raw)
            if !types.contains(type) { types.append(type) }
        }
        return types
    }()

    private static let filePromiseQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.momoagent.mac.composer-file-promises"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    static func resolveRegularFileURL(_ url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        let pathURL = (url as NSURL).filePathURL ?? url
        let resolved = pathURL.resolvingSymlinksInPath()
        guard (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            return nil
        }
        return pathURL
    }

    private static func rawFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        if let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !objects.isEmpty {
            return objects
        }
        var rawURLs: [URL] = []
        for item in pasteboard.pasteboardItems ?? [] {
            if let data = item.data(forType: .fileURL), let url = URL(dataRepresentation: data, relativeTo: nil) {
                rawURLs.append(url)
            } else if let str = item.string(forType: .fileURL), let url = URL(string: str) {
                rawURLs.append(url)
            }
        }
        return rawURLs
    }

    private static func hasRegularFileURL(in pasteboard: NSPasteboard) -> Bool {
        rawFileURLs(from: pasteboard).contains { resolveRegularFileURL($0) != nil }
    }

    static func extractFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        var seen: Set<String> = []
        var result: [URL] = []
        for candidate in rawFileURLs(from: pasteboard) {
            guard let resolved = resolveRegularFileURL(candidate) else { continue }
            let key = resolved.resolvingSymlinksInPath().path
            if seen.insert(key).inserted {
                result.append(resolved)
            }
        }
        return result
    }

    private static func hasMeaningfulPlainText(in pasteboard: NSPasteboard) -> Bool {
        guard let text = pasteboard.string(forType: .string) else { return false }
        return text.unicodeScalars.contains { scalar in
            scalar != "\u{FFFC}" && !CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
    }

    private static func candidateImageTypes(for item: NSPasteboardItem) -> [NSPasteboard.PasteboardType] {
        var types = preferredImageTypes.filter { item.types.contains($0) }
        for type in item.types where type != .fileURL && !types.contains(type) {
            if UTType(type.rawValue)?.conforms(to: .image) == true {
                types.append(type)
            }
        }
        return types
    }

    private static func suggestedImageName(for item: NSPasteboardItem) -> String? {
        if let name = item.string(forType: urlNameType)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        if let rawURL = item.string(forType: .URL), let url = URL(string: rawURL) {
            let last = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            if !last.isEmpty, last != "/" { return last }
        }
        return nil
    }

    private static func hasDirectImage(in pasteboard: NSPasteboard) -> Bool {
        (pasteboard.pasteboardItems ?? []).contains { !candidateImageTypes(for: $0).isEmpty }
    }

    private static func isDecodableImageData(_ data: Data) -> Bool {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return false
        }
        return CGImageSourceGetCount(source) > 0
    }

    static func extractRawImages(from pasteboard: NSPasteboard) -> [MacAttachmentRawImage] {
        guard let items = pasteboard.pasteboardItems else { return [] }
        var images: [MacAttachmentRawImage] = []
        for item in items {
            for imageType in candidateImageTypes(for: item) {
                if let data = item.data(forType: imageType), !data.isEmpty {
                    images.append(MacAttachmentRawImage(data: data, suggestedName: suggestedImageName(for: item)))
                    break
                }
            }
        }
        if !images.isEmpty { return images }
        // Fallback for Apple Notes / Mail / TextEdit copying inline image attachments as RTFD.
        for item in items {
            guard let rtfdType = item.availableType(from: [.rtfd, flatRTFDType]),
                  let rtfdData = item.data(forType: rtfdType),
                  let attributed = NSAttributedString(rtfd: rtfdData, documentAttributes: nil) else { continue }
            attributed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attributed.length)) { value, _, _ in
                guard let attachment = value as? NSTextAttachment,
                      let wrapper = attachment.fileWrapper,
                      let contents = wrapper.regularFileContents,
                      isDecodableImageData(contents) else { return }
                let filename = wrapper.preferredFilename ?? wrapper.filename
                images.append(MacAttachmentRawImage(data: contents, suggestedName: filename))
            }
        }
        return images
    }

    /// Lightweight metadata check (avoids triggering lazy TIFF providers during hover or key repeat).
    static func hasAttachablePaste(in pasteboard: NSPasteboard) -> Bool {
        if hasRegularFileURL(in: pasteboard) { return true }
        guard !hasMeaningfulPlainText(in: pasteboard) else { return false }
        if hasDirectImage(in: pasteboard) { return true }
        let hasRTFD = (pasteboard.pasteboardItems ?? []).contains { $0.availableType(from: [.rtfd, flatRTFDType]) != nil }
        return hasRTFD && !extractRawImages(from: pasteboard).isEmpty
    }

    static func extractForPaste(from pasteboard: NSPasteboard) -> MacAttachmentDropPayload? {
        let files = extractFileURLs(from: pasteboard)
        if !files.isEmpty { return .files(files) }
        guard !hasMeaningfulPlainText(in: pasteboard) else { return nil }
        let images = extractRawImages(from: pasteboard)
        return images.isEmpty ? nil : .rawImages(images)
    }

    static func hasFilePromises(in pasteboard: NSPasteboard) -> Bool {
        let promiseTypes = Set(NSFilePromiseReceiver.readableDraggedTypes)
        return (pasteboard.types ?? []).contains { promiseTypes.contains($0.rawValue) }
    }

    static func canAcceptDrop(from pasteboard: NSPasteboard) -> Bool {
        hasRegularFileURL(in: pasteboard) || hasFilePromises(in: pasteboard) || hasDirectImage(in: pasteboard)
    }

    /// Must be called synchronously inside `NSDraggingDestination.performDragOperation(_:)`.
    @MainActor
    static func extractForDrop(from pasteboard: NSPasteboard) -> MacAttachmentDropPayload? {
        let files = extractFileURLs(from: pasteboard)
        if !files.isEmpty { return .files(files) }
        if let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver],
           !receivers.isEmpty {
            let fallbackImages = extractRawImages(from: pasteboard)
            if let batch = startReceivingPromises(receivers, fallbackImages: fallbackImages) {
                return .promisedFiles(batch)
            }
            return fallbackImages.isEmpty ? nil : .rawImages(fallbackImages)
        }
        let images = extractRawImages(from: pasteboard)
        return images.isEmpty ? nil : .rawImages(images)
    }

    private final class PromiseBatchCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var remainingByReceiver: [Int]
        private var urls: [URL] = []
        private var hadError = false
        private var continuation: CheckedContinuation<(urls: [URL], hadError: Bool), Never>?
        private var completed = false
        private var timeoutItem: DispatchWorkItem?

        init(expectedCounts: [Int]) {
            self.remainingByReceiver = expectedCounts
        }

        func armTimeout(_ item: DispatchWorkItem) {
            lock.lock()
            if completed {
                lock.unlock()
                item.cancel()
            } else {
                timeoutItem = item
                lock.unlock()
            }
        }

        func record(receiverIndex: Int, url: URL?, error: Error?) {
            var contToResume: CheckedContinuation<(urls: [URL], hadError: Bool), Never>?
            var result: (urls: [URL], hadError: Bool)?
            var timeoutToCancel: DispatchWorkItem?
            lock.lock()
            if error != nil {
                hadError = true
                remainingByReceiver[receiverIndex] = 0
            } else if let url {
                urls.append(url)
                remainingByReceiver[receiverIndex] = max(0, remainingByReceiver[receiverIndex] - 1)
            }
            if !completed, remainingByReceiver.allSatisfy({ $0 == 0 }) {
                completed = true
                result = (urls, hadError)
                contToResume = continuation
                continuation = nil
                timeoutToCancel = timeoutItem
                timeoutItem = nil
            }
            lock.unlock()
            timeoutToCancel?.cancel()
            if let contToResume, let result {
                contToResume.resume(returning: result)
            }
        }

        func finishWithTimeout() {
            var contToResume: CheckedContinuation<(urls: [URL], hadError: Bool), Never>?
            var result: (urls: [URL], hadError: Bool)?
            lock.lock()
            if !completed {
                completed = true
                hadError = true
                result = (urls, hadError)
                contToResume = continuation
                continuation = nil
                timeoutItem = nil
            }
            lock.unlock()
            if let contToResume, let result {
                contToResume.resume(returning: result)
            }
        }

        func awaitResult() async -> (urls: [URL], hadError: Bool) {
            await withCheckedContinuation { cont in
                lock.lock()
                if completed {
                    let result = (urls, hadError)
                    lock.unlock()
                    cont.resume(returning: result)
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        }
    }

    @MainActor
    static func startReceivingPromises(
        _ receivers: [NSFilePromiseReceiver],
        fallbackImages: [MacAttachmentRawImage],
        timeoutSeconds: TimeInterval = 30
    ) -> MacPromisedFileBatch? {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-drop-\(UUID().uuidString.lowercased())", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let expectedCounts = receivers.map { max(1, $0.fileNames.count) }
        let collector = PromiseBatchCollector(expectedCounts: expectedCounts)
        let timeout = DispatchWorkItem { collector.finishWithTimeout() }
        collector.armTimeout(timeout)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)
        for (index, receiver) in receivers.enumerated() {
            receiver.receivePromisedFiles(atDestination: tempDir, options: [:], operationQueue: filePromiseQueue) { fileURL, error in
                collector.record(receiverIndex: index, url: error == nil ? fileURL : nil, error: error)
            }
        }
        return MacPromisedFileBatch(
            tempDirectory: tempDir,
            expectedCount: expectedCounts.reduce(0, +),
            receive: { await collector.awaitResult() },
            fallbackImages: fallbackImages
        )
    }
}

/// Coordinates chat-pane drag drops into `ClientComposer` with owner-scoped registration so remounts never clobber handlers.
@MainActor @Observable
final class MacComposerDropBridge {
    var isExternalDragTargeted = false
    @ObservationIgnored private var ownerID: UUID?
    @ObservationIgnored private var onDrop: ((MacAttachmentDropPayload) -> Void)?

    func register(owner: UUID, handler: @escaping (MacAttachmentDropPayload) -> Void) {
        ownerID = owner
        onDrop = handler
    }

    func unregister(owner: UUID) {
        guard ownerID == owner else { return }
        ownerID = nil
        onDrop = nil
    }

    func deliver(_ payload: MacAttachmentDropPayload) {
        guard let onDrop else {
            payload.discard()
            return
        }
        onDrop(payload)
    }
}

/// Transparent AppKit `NSDraggingDestination` placed in `.overlay(...)` above `TextField` / `WKWebView`
/// so image/file drags are intercepted ahead of `_SystemTextFieldFieldEditor` while normal mouse clicks,
/// text selection, hover states, and plain-text drags pass through untouched.
final class MacComposerDropNSView: NSView {
    var isDropEnabled: Bool = true {
        didSet {
            if isDropEnabled != oldValue {
                syncDraggedTypes(deferTargetReset: true)
            }
        }
    }
    var onTargetedChange: (Bool) -> Void = { _ in }
    var onDrop: (MacAttachmentDropPayload) -> Void = { _ in }
    private(set) var isCurrentlyTargeted = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        syncDraggedTypes(deferTargetReset: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func syncDraggedTypes(deferTargetReset: Bool) {
        if isDropEnabled {
            registerForDraggedTypes(MacComposerPasteboard.draggedTypes)
        } else {
            unregisterDraggedTypes()
            setTargeted(false, deferCallback: deferTargetReset)
        }
    }

    func setTargeted(_ value: Bool, deferCallback: Bool = false) {
        guard isCurrentlyTargeted != value else { return }
        isCurrentlyTargeted = value
        if deferCallback {
            let callback = onTargetedChange
            DispatchQueue.main.async { callback(value) }
        } else {
            onTargetedChange(value)
        }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard isDropEnabled, MacComposerPasteboard.canAcceptDrop(from: sender.draggingPasteboard) else {
            setTargeted(false)
            return []
        }
        setTargeted(true)
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        setTargeted(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        setTargeted(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { setTargeted(false) }
        guard isDropEnabled,
              let payload = MacComposerPasteboard.extractForDrop(from: sender.draggingPasteboard) else {
            return false
        }
        onDrop(payload)
        return true
    }
}

struct MacComposerDropOverlay: NSViewRepresentable {
    @Binding var isTargeted: Bool
    var onDrop: (MacAttachmentDropPayload) -> Void

    func makeNSView(context: Context) -> MacComposerDropNSView {
        let view = MacComposerDropNSView(frame: .zero)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: MacComposerDropNSView, context: Context) {
        nsView.onTargetedChange = { targeted in
            if isTargeted != targeted {
                isTargeted = targeted
            }
        }
        nsView.onDrop = onDrop
        nsView.isDropEnabled = context.environment.isEnabled
    }

    static func dismantleNSView(_ nsView: MacComposerDropNSView, coordinator: ()) {
        nsView.unregisterDraggedTypes()
        nsView.setTargeted(false, deferCallback: true)
        nsView.onTargetedChange = { _ in }
        nsView.onDrop = { _ in }
    }
}

/// Preserves a single structural identity for the Mac composer `TextField` across compact/expanded transitions
/// so AppKit never tears down the active `NSTextField` or its field editor while the user is typing.
struct MacComposerAdaptiveLayout: Layout {
    var expanded: Bool
    var hasAttachmentControl: Bool
    var hasTopAccessories: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = (proposal.width?.isFinite == true) ? max(180, proposal.width!) : 480
        let offset = hasAttachmentControl ? 1 : 0
        guard subviews.count >= offset + 3 else { return CGSize(width: width, height: 44) }
        let attachSize = hasAttachmentControl ? subviews[0].sizeThatFits(.unspecified) : .zero
        let hintSize = subviews[offset + 1].sizeThatFits(.unspecified)
        let sendSize = subviews[offset + 2].sizeThatFits(.unspecified)

        if expanded {
            let topPad: CGFloat = hasTopAccessories ? 8 : 13
            let inputWidth = max(60, width - 30)
            let inputSize = subviews[offset].sizeThatFits(ProposedViewSize(width: inputWidth, height: nil))
            let toolbarHeight = max(attachSize.height, sendSize.height, hintSize.height)
            return CGSize(width: width, height: topPad + inputSize.height + 8 + toolbarHeight + 7)
        } else {
            let leading: CGFloat = hasAttachmentControl ? (7 + attachSize.width + 7 + 2) : 17
            let trailing: CGFloat = 7 + sendSize.width + 7
            let inputWidth = max(60, width - leading - trailing)
            let inputSize = subviews[offset].sizeThatFits(ProposedViewSize(width: inputWidth, height: nil))
            let height = max(44, inputSize.height + 16, attachSize.height + 14, sendSize.height + 14)
            return CGSize(width: width, height: height)
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let offset = hasAttachmentControl ? 1 : 0
        guard subviews.count >= offset + 3 else { return }
        let attachSize = hasAttachmentControl ? subviews[0].sizeThatFits(.unspecified) : .zero
        let hintSize = subviews[offset + 1].sizeThatFits(.unspecified)
        let sendSize = subviews[offset + 2].sizeThatFits(.unspecified)

        if expanded {
            let topPad: CGFloat = hasTopAccessories ? 8 : 13
            let inputWidth = max(60, bounds.width - 30)
            let inputSize = subviews[offset].sizeThatFits(ProposedViewSize(width: inputWidth, height: nil))
            subviews[offset].place(
                at: CGPoint(x: bounds.minX + 15, y: bounds.minY + topPad),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: inputWidth, height: inputSize.height)
            )
            let toolbarHeight = max(attachSize.height, sendSize.height, hintSize.height)
            let toolbarCenterY = bounds.minY + topPad + inputSize.height + 8 + toolbarHeight * 0.5
            if hasAttachmentControl {
                subviews[0].place(
                    at: CGPoint(x: bounds.minX + 8, y: toolbarCenterY),
                    anchor: .leading,
                    proposal: ProposedViewSize(attachSize)
                )
            }
            subviews[offset + 2].place(
                at: CGPoint(x: bounds.maxX - 8, y: toolbarCenterY),
                anchor: .trailing,
                proposal: ProposedViewSize(sendSize)
            )
            subviews[offset + 1].place(
                at: CGPoint(x: bounds.maxX - 8 - sendSize.width - 8, y: toolbarCenterY),
                anchor: .trailing,
                proposal: ProposedViewSize(hintSize)
            )
        } else {
            let leading: CGFloat = hasAttachmentControl ? (7 + attachSize.width + 7 + 2) : 17
            let trailing: CGFloat = 7 + sendSize.width + 7
            let inputWidth = max(60, bounds.width - leading - trailing)
            let inputSize = subviews[offset].sizeThatFits(ProposedViewSize(width: inputWidth, height: nil))
            let midY = bounds.midY
            if hasAttachmentControl {
                subviews[0].place(
                    at: CGPoint(x: bounds.minX + 7, y: midY),
                    anchor: .leading,
                    proposal: ProposedViewSize(attachSize)
                )
            }
            subviews[offset].place(
                at: CGPoint(x: bounds.minX + leading, y: midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: inputWidth, height: inputSize.height)
            )
            subviews[offset + 2].place(
                at: CGPoint(x: bounds.maxX - 7, y: midY),
                anchor: .trailing,
                proposal: ProposedViewSize(sendSize)
            )
            subviews[offset + 1].place(
                at: CGPoint(x: bounds.maxX - 7 - sendSize.width - 8, y: midY),
                anchor: .trailing,
                proposal: ProposedViewSize(hintSize)
            )
        }
    }
}
#else
import UIKit
import OSLog
import Observation
import PhotosUI
import UniformTypeIdentifiers
import MoMoAgentClient
import MoMoContracts

/// Privacy-safe rolling diagnostics for iOS keyboard lifecycle, frame transitions, and UITextInput milestones.
/// Logs ONLY static event names, frame dimensions, text length counts, responder booleans, and IME language
/// identifier — never user text or message content.
enum KeyboardDiagnosticsLog {
    private static let logger = Logger(subsystem: "com.momoagent.ios", category: "Keyboard")
    private static let queue = DispatchQueue(label: "com.momoagent.ios.keyboard-diag", qos: .utility)
    private static let maxBytes = 64 * 1024
    /// Owned exclusively by `queue` so ISO-8601 ICU formatting never runs on Main Thread.
    private nonisolated(unsafe) static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func record(_ event: String, details: String = "") {
        let line = details.isEmpty ? event : "\(event) \(details)"
        logger.notice("\(line, privacy: .public)")
        #if !targetEnvironment(simulator)
        let now = Date()
        queue.async {
            let timestamp = isoFormatter.string(from: now)
            let entry = "\(timestamp) \(line)\n"
            guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
            let url = caches.appendingPathComponent("keyboard-diag.log")
            let data = Data(entry.utf8)
            if let existing = try? Data(contentsOf: url), existing.count + data.count > maxBytes {
                let tail = existing.suffix(maxBytes / 2)
                var trimmed = Data(tail)
                trimmed.append(data)
                try? trimmed.write(to: url, options: .atomic)
            } else if FileManager.default.fileExists(atPath: url.path),
                      let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
        #endif
    }

    /// Reads the tail of the privacy-safe diagnostics log completely off Main Thread for
    /// remote upload to the paired Mac.
    static func readTailOffMain(maxBytes limit: Int = 48 * 1024) async -> (text: String, byteCount: Int)? {
        #if targetEnvironment(simulator)
        return nil
        #else
        await withCheckedContinuation { continuation in
            queue.async {
                guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
                    continuation.resume(returning: nil)
                    return
                }
                let url = caches.appendingPathComponent("keyboard-diag.log")
                guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                let slice = data.count > limit ? data.suffix(limit) : data
                let text = String(decoding: slice, as: UTF8.self)
                continuation.resume(returning: (text, data.count))
            }
        }
        #endif
    }
}

/// Purely observational Main-RunLoop stall monitor active ONLY while the chat composer is focused.
/// Never mutates UIKit/IME state; logs `mainStall` / `mainStallOngoing` to `KeyboardDiagnosticsLog`
/// when Main Thread fails to service an async ping within 250 ms.
private final class FocusedMainThreadStallMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.momoagent.ios.main-stall-monitor", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var active = false
    private var probeInFlight = false
    private var probeSentNs: UInt64 = 0
    private var lastOngoingReportNs: UInt64 = 0

    deinit {
        let timer = self.timer
        queue.async {
            timer?.cancel()
        }
    }

    func start() {
        #if !targetEnvironment(simulator)
        queue.async { [weak self] in
            guard let self, !self.active else { return }
            self.active = true
            self.probeInFlight = false
            self.probeSentNs = 0
            self.lastOngoingReportNs = 0
            let source = DispatchSource.makeTimerSource(queue: self.queue)
            source.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(50))
            source.setEventHandler { [weak self] in
                self?.tickOnQueue()
            }
            self.timer = source
            source.resume()
        }
        #endif
    }

    func stop() {
        #if !targetEnvironment(simulator)
        queue.async { [weak self] in
            guard let self else { return }
            self.active = false
            self.probeInFlight = false
            self.timer?.cancel()
            self.timer = nil
        }
        #endif
    }

    private func tickOnQueue() {
        guard active else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        if probeInFlight {
            let elapsedNs = nowNs &- probeSentNs
            if elapsedNs >= 1_000_000_000, nowNs &- lastOngoingReportNs >= 2_000_000_000 {
                lastOngoingReportNs = nowNs
                KeyboardDiagnosticsLog.record("mainStallOngoing", details: "ms=\(elapsedNs / 1_000_000)")
            }
            return
        }
        probeInFlight = true
        probeSentNs = nowNs
        let sentNs = nowNs
        DispatchQueue.main.async { [weak self] in
            let ackNs = DispatchTime.now().uptimeNanoseconds
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self else { return }
                self.probeInFlight = false
                guard self.active else { return }
                let lagMs = (ackNs &- sentNs) / 1_000_000
                if lagMs >= 250 {
                    KeyboardDiagnosticsLog.record("mainStall", details: "ms=\(lagMs)")
                }
            }
        }
    }
}

/// State of the floating iOS Liquid Glass scroll-to-bottom button synced from `chat.js`.
struct ChatJumpButtonState: Equatable, Sendable {
    var visible: Bool = false
    var hasNew: Bool = false
    var label: String = ""
    var accessibilityLabel: String = String(localized: "回到最新消息")

    static let hidden = ChatJumpButtonState()
}

/// Refined Taptic Engine feedback for iPhone chat send, receive, and jump-to-bottom interactions.
@MainActor
enum ChatHaptics {
    enum ReceiveFeedback: Equatable {
        case none
        case replyCompleted
        case messageReceived
    }

    private static let send = UIImpactFeedbackGenerator(style: .medium)
    private static let receive = UIImpactFeedbackGenerator(style: .soft)
    private static let subtle = UIImpactFeedbackGenerator(style: .light)
    private static var lastReplyStartedAt: ContinuousClock.Instant?
    private static var lastReceiveAt: ContinuousClock.Instant?

    static func prepareForSend() {
        send.prepare()
    }

    static func messageSent() {
        send.impactOccurred(intensity: 0.65)
        send.prepare()
    }

    static func jumpToBottom() {
        subtle.impactOccurred(intensity: 0.55)
        subtle.prepare()
    }

    static func replyStarted(now: ContinuousClock.Instant = .now) {
        lastReplyStartedAt = now
        guard canFireReceive(at: now) else { return }
        receive.impactOccurred(intensity: 0.72)
        receive.prepare()
    }

    static func messageReceived(now: ContinuousClock.Instant = .now) {
        let decision = classifyReceive(startedAt: lastReplyStartedAt, now: now)
        lastReplyStartedAt = nil
        guard decision != .none, canFireReceive(at: now) else { return }
        switch decision {
        case .replyCompleted:
            subtle.impactOccurred(intensity: 0.45)
            subtle.prepare()
        case .messageReceived:
            receive.impactOccurred(intensity: 0.85)
            receive.prepare()
        case .none:
            break
        }
    }

    /// Distinguishes a direct non-streamed message, a short stream (<800ms, no double-buzz),
    /// and a long stream settling (>=800ms, subtle completion tap).
    static func classifyReceive(
        startedAt: ContinuousClock.Instant?,
        now: ContinuousClock.Instant,
        completionMinStreamInterval: Duration = .milliseconds(800)
    ) -> ReceiveFeedback {
        guard let startedAt else { return .messageReceived }
        return startedAt.duration(to: now) >= completionMinStreamInterval ? .replyCompleted : .none
    }

    private static func canFireReceive(at now: ContinuousClock.Instant) -> Bool {
        if let last = lastReceiveAt, last.duration(to: now) < .milliseconds(250) { return false }
        lastReceiveAt = now
        return true
    }
}

/// Imperative + leaf-observable bridge between the chat screen and the pure-UIKit
/// `NativeChatComposerBarView` so parent SwiftUI re-renders during connecting/recovery never
/// rebuild or touch `ComposerUITextView`.
@MainActor @Observable
final class ComposerHostBridge {
    var focusRequestToken: UInt64 = 0
    var voiceInputEnabled: Bool = true
    @ObservationIgnored private(set) var jumpButtonState: ChatJumpButtonState = .hidden
    @ObservationIgnored var onJumpStateChange: ((ChatJumpButtonState) -> Void)?
    @ObservationIgnored var onJumpToBottom: () -> Void = {}
    @ObservationIgnored private(set) weak var transcriptScrollView: UIScrollView?
    @ObservationIgnored var onTranscriptScrollViewChange: ((UIScrollView?) -> Void)?
    @ObservationIgnored var canDictate: () -> Bool = { false }
    @ObservationIgnored var dictate: (@Sendable ([Float]) async throws -> String)?
    @ObservationIgnored var stopPlayback: () async -> Void = {}
    @ObservationIgnored var onCompose: () -> Void = {}
    @ObservationIgnored var onEndEditing: () -> Void = {}
    @ObservationIgnored var onBottomInsetChange: (CGFloat) -> Void = { _ in }
    @ObservationIgnored var onSent: () -> Void = {}
    @ObservationIgnored var onPreviewAttachment: (AgentAttachment) -> Void = { _ in }
    @ObservationIgnored var onError: (String) -> Void = { _ in }

    func updateJumpState(_ state: ChatJumpButtonState) {
        guard jumpButtonState != state else { return }
        jumpButtonState = state
        onJumpStateChange?(state)
    }

    func setTranscriptScrollView(_ scrollView: UIScrollView?) {
        guard transcriptScrollView !== scrollView else { return }
        transcriptScrollView = scrollView
        onTranscriptScrollViewChange?(scrollView)
    }
}

/// Native UIKit container that docks the pure-UIKit `NativeChatComposerBarView` directly inside
/// `ChatKeyboardDockedViewController` via an explicit `composerBottomConstraint` pinned to
/// `view.safeAreaLayoutGuide.bottomAnchor` — with ZERO `UIHostingController` and ZERO
/// `UIViewRepresentable` wrapping `ComposerUITextView`:
/// - Eliminates both SwiftUI keyboard safe-area blank-gap desyncs and iOS 26/27
///   `UIKeyboardLayoutGuide` corruption after `UITabBarController` tab round-trips;
/// - Eliminates `UIHostingController(sizingOptions: [.intrinsicContentSize])` ↔ `UITextView`
///   sizing feedback loops during 3rd-party Chinese IME (`markedTextRange`) composition;
/// - Cleanly resigns the chat composer and resets the bottom offset in `viewWillDisappear`
///   before tab switches or modals detach it.
struct ChatKeyboardDockedContainer<Content: View>: View {
    let store: RemoteTaskStore
    let composerController: NativeComposerController
    let editingState: ComposerEditingState
    let bridge: ComposerHostBridge
    var prompt: String = String(localized: "发消息给 MoMo")
    let onSend: () -> Void
    @ViewBuilder let content: () -> Content

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(EarphoneCaptureRuntime.self) private var earphone: EarphoneCaptureRuntime?
    @Environment(PhoneRemoteAgent.self) private var remoteAgent: PhoneRemoteAgent?
    @Environment(AudioUploadCoordinator.self) private var uploader: AudioUploadCoordinator?

    var body: some View {
        ChatKeyboardDockedRepresentable(
            store: store,
            composerController: composerController,
            editingState: editingState,
            bridge: bridge,
            earphone: earphone,
            prompt: prompt,
            onSend: onSend,
            content: bridgedContent(content())
        )
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .ignoresSafeArea(.container, edges: [.top, .bottom])
    }

    private func bridgedContent<V: View>(_ view: V) -> some View {
        view
            .environment(\.scenePhase, scenePhase)
            .environment(\.openURL, openURL)
            .environment(\.colorScheme, colorScheme)
            .environment(earphone)
            .environment(remoteAgent)
            .environment(uploader)
    }
}

private struct ChatKeyboardDockedRepresentable<Content: View>: UIViewControllerRepresentable {
    let store: RemoteTaskStore
    let composerController: NativeComposerController
    let editingState: ComposerEditingState
    let bridge: ComposerHostBridge
    let earphone: EarphoneCaptureRuntime?
    let prompt: String
    let onSend: () -> Void
    let content: Content

    func makeUIViewController(context: Context) -> ChatKeyboardDockedViewController<Content> {
        ChatKeyboardDockedViewController(
            store: store,
            composerController: composerController,
            editingState: editingState,
            bridge: bridge,
            earphone: earphone,
            prompt: prompt,
            onSend: onSend,
            content: content
        )
    }

    func updateUIViewController(_ controller: ChatKeyboardDockedViewController<Content>, context: Context) {
        controller.update(
            content: content,
            store: store,
            composerController: composerController,
            editingState: editingState,
            bridge: bridge,
            earphone: earphone,
            prompt: prompt,
            onSend: onSend
        )
    }
}

/// Pass-through `UIVisualEffectView` hosting `UIGlassContainerEffect` so nearby Liquid Glass
/// controls (floating scroll-to-bottom button + composer pill) share one glass sampling region
/// while forwarding all touches outside those controls directly to the underlying transcript.
@MainActor
private final class PassthroughGlassContainerView: UIVisualEffectView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01, isUserInteractionEnabled else { return nil }
        for subview in contentView.subviews.reversed() {
            guard !subview.isHidden, subview.alpha > 0.01, subview.isUserInteractionEnabled else { continue }
            let local = convert(point, to: subview)
            if let hit = subview.hitTest(local, with: event) {
                return hit
            }
        }
        return nil
    }
}

/// Native UIKit floating Liquid Glass scroll-to-bottom button (`UIButton.Configuration.glass()`
/// on iOS 26+) anchored above the composer pill inside the shared `UIGlassContainerEffect`.
@MainActor
final class NativeChatJumpToBottomButton: UIButton {
    var onTap: () -> Void = {}

    private var heightConstraint: NSLayoutConstraint!
    private var minWidthConstraint: NSLayoutConstraint!
    private var currentState: ChatJumpButtonState = .hidden
    private var hasAppliedInitialState = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "assistant.jumpToBottom"
        isHidden = true
        alpha = 0
        heightConstraint = heightAnchor.constraint(equalToConstant: 38)
        minWidthConstraint = widthAnchor.constraint(greaterThanOrEqualToConstant: 38)
        NSLayoutConstraint.activate([heightConstraint, minWidthConstraint])
        addAction(UIAction { [weak self] _ in
            ChatHaptics.jumpToBottom()
            self?.onTap()
        }, for: .touchUpInside)
        update(state: .hidden, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard !isHidden, alpha > 0.01 else { return false }
        return bounds.insetBy(dx: min(0, (bounds.width - 44) * 0.5), dy: min(0, (bounds.height - 44) * 0.5)).contains(point)
    }

    func update(state: ChatJumpButtonState, animated: Bool = true) {
        let previous = currentState
        let shouldAnimate = animated && hasAppliedInitialState && !UIAccessibility.isReduceMotionEnabled && window != nil
        currentState = state
        hasAppliedInitialState = true

        let hasNewLabel = state.hasNew && !state.label.isEmpty
        var config: UIButton.Configuration = if #available(iOS 26.0, *) { .glass() } else { .bordered() }
        config.cornerStyle = .capsule
        config.baseForegroundColor = UIColor(named: "PhoneInk") ?? .label
        config.imagePlacement = .trailing
        config.imagePadding = 5
        config.image = UIImage(
            systemName: "arrow.down",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: hasNewLabel ? 12 : 15, weight: .semibold, scale: .medium)
        )
        if hasNewLabel {
            var attrs = AttributeContainer()
            attrs.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13, weight: .medium))
            config.attributedTitle = AttributedString(state.label, attributes: attrs)
            config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
        } else {
            config.title = nil
            config.contentInsets = .zero
        }
        configuration = config
        accessibilityLabel = state.accessibilityLabel.isEmpty ? String(localized: "回到最新消息") : state.accessibilityLabel

        let targetHeight: CGFloat = hasNewLabel ? 36 : 38
        heightConstraint.constant = targetHeight
        minWidthConstraint.constant = targetHeight

        let visibilityChanged = previous.visible != state.visible
        if state.visible {
            isHidden = false
            if visibilityChanged && shouldAnimate {
                alpha = 0
                transform = CGAffineTransform(translationX: 0, y: 6).scaledBy(x: 0.86, y: 0.86)
                UIView.animate(
                    withDuration: 0.24,
                    delay: 0,
                    usingSpringWithDamping: 0.84,
                    initialSpringVelocity: 0.2,
                    options: [.beginFromCurrentState, .allowUserInteraction]
                ) {
                    self.alpha = 1
                    self.transform = .identity
                }
            } else {
                alpha = 1
                transform = .identity
            }
        } else if visibilityChanged && shouldAnimate {
            UIView.animate(
                withDuration: 0.16,
                delay: 0,
                options: [.beginFromCurrentState, .curveEaseIn, .allowUserInteraction]
            ) {
                self.alpha = 0
                self.transform = CGAffineTransform(translationX: 0, y: 4).scaledBy(x: 0.88, y: 0.88)
            } completion: { [weak self] _ in
                guard let self, !self.currentState.visible else { return }
                self.isHidden = true
                self.transform = .identity
            }
        } else {
            alpha = 0
            transform = .identity
            isHidden = true
        }
    }
}

@MainActor
final class ChatKeyboardDockedViewController<Content: View>: UIViewController {
    weak var composerController: NativeComposerController?
    private weak var bridge: ComposerHostBridge?
    private let contentHost: UIHostingController<Content>
    private let glassChromeContainer = PassthroughGlassContainerView(effect: nil)
    private var bottomEdgeInteraction: NSObject?
    let jumpToBottomButton = NativeChatJumpToBottomButton()
    let composerBar: NativeChatComposerBarView
    private var contentBottomConstraint: NSLayoutConstraint?
    private var composerBottomConstraint: NSLayoutConstraint?
    private var composerLeadingConstraint: NSLayoutConstraint?
    private var composerTrailingConstraint: NSLayoutConstraint?
    private weak var cachedTabBar: UITabBar?
    private var restingComposerHeight: CGFloat = 52
    private var keyboardOverlapFromBottom: CGFloat = 0
    private var lastReportedBottomInset: CGFloat = 0
    private var bottomInsetTask: Task<Void, Never>?
    private var isViewVisible = false
    private let composerVerticalMargin: CGFloat = 8
    private static var defaultComposerHorizontalMargin: CGFloat {
        if #available(iOS 26.0, *) { return 21 }
        return 16
    }
    nonisolated(unsafe) private var keyboardObservers: [NSObjectProtocol] = []

    init(
        store: RemoteTaskStore?,
        composerController: NativeComposerController,
        editingState: ComposerEditingState? = nil,
        bridge: ComposerHostBridge? = nil,
        earphone: EarphoneCaptureRuntime? = nil,
        prompt: String = String(localized: "发消息给 MoMo"),
        onSend: @escaping () -> Void = {},
        content: Content
    ) {
        self.composerController = composerController
        self.bridge = bridge
        self.contentHost = UIHostingController(rootView: content)
        self.composerBar = NativeChatComposerBarView(
            store: store,
            controller: composerController,
            editingState: editingState,
            bridge: bridge,
            earphone: earphone,
            prompt: prompt,
            onSend: onSend
        )
        super.init(nibName: nil, bundle: nil)
        self.composerBar.presentingViewController = { [weak self] in self }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        bottomInsetTask?.cancel()
        let center = NotificationCenter.default
        for observer in keyboardObservers {
            center.removeObserver(observer)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(named: "PhoneBackground") ?? .systemBackground

        contentHost.safeAreaRegions = [.container]
        contentHost.additionalSafeAreaInsets.bottom = restingComposerHeight + composerVerticalMargin * 2
        contentHost.view.backgroundColor = .clear
        contentHost.view.translatesAutoresizingMaskIntoConstraints = false
        contentHost.view.setContentHuggingPriority(.defaultLow, for: .vertical)
        contentHost.view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        glassChromeContainer.translatesAutoresizingMaskIntoConstraints = false
        if #available(iOS 26.0, *) {
            let containerEffect = UIGlassContainerEffect()
            containerEffect.spacing = 12
            glassChromeContainer.effect = containerEffect
            let edgeInteraction = UIScrollEdgeElementContainerInteraction()
            edgeInteraction.edge = .bottom
            composerBar.addInteraction(edgeInteraction)
            bottomEdgeInteraction = edgeInteraction
        }

        jumpToBottomButton.translatesAutoresizingMaskIntoConstraints = false
        jumpToBottomButton.onTap = { [weak self] in
            self?.bridge?.onJumpToBottom()
        }

        composerBar.translatesAutoresizingMaskIntoConstraints = false
        composerBar.setContentHuggingPriority(.required, for: .vertical)
        composerBar.setContentCompressionResistancePriority(UILayoutPriority(751), for: .vertical)

        addChild(contentHost)
        view.addSubview(contentHost.view)
        contentHost.didMove(toParent: self)

        view.addSubview(glassChromeContainer)
        glassChromeContainer.contentView.addSubview(jumpToBottomButton)
        glassChromeContainer.contentView.addSubview(composerBar)

        let contentBottom = contentHost.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        contentBottomConstraint = contentBottom

        let bottomConstraint = composerBar.bottomAnchor.constraint(
            equalTo: view.safeAreaLayoutGuide.bottomAnchor,
            constant: -composerVerticalMargin
        )
        composerBottomConstraint = bottomConstraint

        let initialHorizontalMargin = Self.defaultComposerHorizontalMargin
        let leadingConstraint = composerBar.leadingAnchor.constraint(
            equalTo: glassChromeContainer.contentView.leadingAnchor,
            constant: initialHorizontalMargin
        )
        let trailingConstraint = composerBar.trailingAnchor.constraint(
            equalTo: glassChromeContainer.contentView.trailingAnchor,
            constant: -initialHorizontalMargin
        )
        composerLeadingConstraint = leadingConstraint
        composerTrailingConstraint = trailingConstraint

        // Keep `contentHost.view` full-bleed and decoupled from `composerBar.topAnchor` so:
        // 1) Scrolling chat messages refract naturally beneath the floating iOS 26 Liquid Glass
        //    composer pill and jump-to-bottom button;
        // 2) Keyboard frame jumps (e.g. WeType 0 -> 75 -> 361 -> 320 -> 361) and 1..5 line
        //    composer growth NEVER resize `UIHostingController` or `ChatWKWebView` synchronously.
        NSLayoutConstraint.activate([
            contentHost.view.topAnchor.constraint(equalTo: view.topAnchor),
            contentHost.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentHost.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            contentBottom,

            glassChromeContainer.topAnchor.constraint(equalTo: view.topAnchor),
            glassChromeContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            glassChromeContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            glassChromeContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            leadingConstraint,
            trailingConstraint,
            bottomConstraint,

            jumpToBottomButton.centerXAnchor.constraint(equalTo: glassChromeContainer.contentView.centerXAnchor),
            jumpToBottomButton.bottomAnchor.constraint(equalTo: composerBar.topAnchor, constant: -12),
            jumpToBottomButton.leadingAnchor.constraint(greaterThanOrEqualTo: glassChromeContainer.contentView.leadingAnchor, constant: 24),
            jumpToBottomButton.trailingAnchor.constraint(lessThanOrEqualTo: glassChromeContainer.contentView.trailingAnchor, constant: -24),
        ])

        wireBridge(bridge)
        installKeyboardObservers()
    }

    private func wireBridge(_ targetBridge: ComposerHostBridge?) {
        targetBridge?.onJumpStateChange = { [weak self] state in
            self?.jumpToBottomButton.update(state: state, animated: true)
        }
        jumpToBottomButton.update(state: targetBridge?.jumpButtonState ?? .hidden, animated: false)
        targetBridge?.onTranscriptScrollViewChange = { [weak self] scrollView in
            self?.attachBottomEdgeScrollView(scrollView)
        }
        attachBottomEdgeScrollView(targetBridge?.transcriptScrollView)
    }

    private func attachBottomEdgeScrollView(_ scrollView: UIScrollView?) {
        if #available(iOS 26.0, *),
           let edgeInteraction = bottomEdgeInteraction as? UIScrollEdgeElementContainerInteraction {
            edgeInteraction.scrollView = scrollView
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        syncComposerHorizontalAlignmentToTabBar()
        let composerHeight = composerBar.bounds.height
        guard composerHeight > 1 else { return }
        if !isComposerOwningKeyboard() && keyboardOverlapFromBottom <= 0.5 {
            syncRestingContentBottomClearance(composerHeight: composerHeight)
        } else if keyboardOverlapFromBottom >= 120 {
            scheduleBottomInsetSync(immediateHide: false)
        }
    }

    /// Aligns the floating Liquid Glass composer capsule horizontally with the iOS 26+ floating
    /// `UITabBar` capsule directly underneath it across all iPhone screen widths. Never mutates
    /// horizontal constraints while the keyboard or composer focus is active to avoid IME reflow.
    private func syncComposerHorizontalAlignmentToTabBar() {
        guard #available(iOS 26.0, *),
              !isComposerOwningKeyboard(),
              keyboardOverlapFromBottom <= 0.5,
              let composerLeadingConstraint,
              let composerTrailingConstraint else {
            return
        }
        let container = glassChromeContainer.contentView
        guard container.bounds.width > 100,
              let targetInsets = resolvedFloatingTabBarHorizontalInsets(in: container) else {
            return
        }
        let leadingDelta = abs(composerLeadingConstraint.constant - targetInsets.leading)
        let trailingDelta = abs(composerTrailingConstraint.constant - (-targetInsets.trailing))
        if leadingDelta > 0.5 || trailingDelta > 0.5 {
            composerLeadingConstraint.constant = targetInsets.leading
            composerTrailingConstraint.constant = -targetInsets.trailing
        }
    }

    private func resolvedFloatingTabBarHorizontalInsets(in container: UIView) -> (leading: CGFloat, trailing: CGFloat)? {
        guard let tabBar = resolveVisibleTabBar() else { return nil }
        let containerWidth = container.bounds.width
        let containerHeight = container.bounds.height
        let tabBarFrame = tabBar.convert(tabBar.bounds, to: container)
        guard tabBarFrame.width > 100,
              tabBarFrame.height > 20,
              tabBarFrame.minY >= containerHeight - 160,
              tabBarFrame.maxY <= containerHeight + 8 else {
            return nil
        }

        // On iOS 26+, `UITabBar` spans full width while its floating glass platter subview is
        // symmetrically inset. Measure that subview geometrically without private class names.
        var platterFrame: CGRect?
        for subview in tabBar.subviews {
            guard !subview.isHidden, subview.alpha > 0.01 else { continue }
            let frame = subview.convert(subview.bounds, to: container)
            guard frame.width >= containerWidth * 0.55,
                  frame.width < containerWidth - 2,
                  frame.height >= 40,
                  frame.minX >= 1,
                  frame.maxX <= containerWidth - 1,
                  abs(frame.midX - containerWidth * 0.5) <= 4 else {
                continue
            }
            if platterFrame == nil || frame.width > platterFrame!.width {
                platterFrame = frame
            }
        }

        if platterFrame == nil,
           tabBarFrame.width >= containerWidth * 0.55,
           tabBarFrame.width < containerWidth - 2,
           tabBarFrame.minX >= 1,
           tabBarFrame.maxX <= containerWidth - 1,
           abs(tabBarFrame.midX - containerWidth * 0.5) <= 4 {
            platterFrame = tabBarFrame
        }

        guard let platter = platterFrame else { return nil }
        let maxReasonableInset = max(48, containerWidth * 0.25)
        let leading = min(maxReasonableInset, max(12, platter.minX))
        let trailing = min(maxReasonableInset, max(12, containerWidth - platter.maxX))
        return (leading, trailing)
    }

    private func resolveVisibleTabBar() -> UITabBar? {
        if let direct = tabBarController?.tabBar, direct.window != nil, !direct.isHidden, direct.alpha > 0.01 {
            cachedTabBar = direct
            return direct
        }
        guard let window = view.window else { return nil }
        if let cached = cachedTabBar, cached.window === window, !cached.isHidden, cached.alpha > 0.01 {
            return cached
        }
        let rootView = window.rootViewController?.view ?? window
        let found = Self.findVisibleTabBar(in: rootView)
        cachedTabBar = found
        return found
    }

    private static func findVisibleTabBar(in root: UIView) -> UITabBar? {
        if let tabBar = root as? UITabBar, !tabBar.isHidden, tabBar.alpha > 0.01 {
            return tabBar
        }
        for subview in root.subviews {
            if let found = findVisibleTabBar(in: subview) {
                return found
            }
        }
        return nil
    }

    private func syncRestingContentBottomClearance(composerHeight: CGFloat) {
        let targetResting = max(52, ceil(composerHeight))
        restingComposerHeight = targetResting
        let targetAdditionalBottom = targetResting + composerVerticalMargin * 2
        if abs(contentHost.additionalSafeAreaInsets.bottom - targetAdditionalBottom) > 1.0 {
            contentHost.additionalSafeAreaInsets.bottom = targetAdditionalBottom
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isViewVisible = true
        if !isComposerOwningKeyboard() {
            keyboardOverlapFromBottom = 0
            applyKeyboardBottomOffset(animated: false)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isViewVisible = true
        syncComposerHorizontalAlignmentToTabBar()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isViewVisible = false
        // Always resign before UITabBarController or a modal detaches the Chat tab so
        // out-of-process 3rd-party IMEs (e.g. WeType) never get stranded on an orphaned responder.
        composerController?.blur(reason: "viewWillDisappear")
        composerController?.resetEditingState()
        composerBar.cancelTransientInputs()
        keyboardOverlapFromBottom = 0
        applyKeyboardBottomOffset(animated: false)
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        syncComposerHorizontalAlignmentToTabBar()
        applyKeyboardBottomOffset(animated: false)
    }

    func update(
        content: Content,
        store: RemoteTaskStore?,
        composerController: NativeComposerController,
        editingState: ComposerEditingState? = nil,
        bridge: ComposerHostBridge? = nil,
        earphone: EarphoneCaptureRuntime? = nil,
        prompt: String = String(localized: "发消息给 MoMo"),
        onSend: @escaping () -> Void = {}
    ) {
        contentHost.rootView = content
        self.composerController = composerController
        let bridgeChanged = self.bridge !== bridge
        self.bridge = bridge
        if bridgeChanged {
            wireBridge(bridge)
        }
        composerBar.updateConfiguration(
            store: store,
            controller: composerController,
            editingState: editingState,
            bridge: bridge,
            earphone: earphone,
            prompt: prompt,
            onSend: onSend
        )
    }

    private func installKeyboardObservers() {
        guard keyboardObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let willShow = center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] note in
            let endFrame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0
            let curveRaw = (note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt) ?? 7
            MainActor.assumeIsolated {
                self?.handleKeyboardFrame(endFrame: endFrame, duration: duration, curveRaw: curveRaw, isHiding: false)
            }
        }
        let willChange = center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
            let endFrame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0
            let curveRaw = (note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt) ?? 7
            MainActor.assumeIsolated {
                self?.handleKeyboardFrame(endFrame: endFrame, duration: duration, curveRaw: curveRaw, isHiding: false)
            }
        }
        let willHide = center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] note in
            let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0
            let curveRaw = (note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt) ?? 7
            MainActor.assumeIsolated {
                self?.handleKeyboardFrame(endFrame: nil, duration: duration, curveRaw: curveRaw, isHiding: true)
            }
        }
        let didHide = center.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleKeyboardFrame(endFrame: nil, duration: 0, curveRaw: 7, isHiding: true)
            }
        }
        keyboardObservers = [willShow, willChange, willHide, didHide]
    }

    private func isComposerOwningKeyboard() -> Bool {
        composerController?.textView?.isFirstResponder == true || composerController?.isFocused == true
    }

    private func handleKeyboardFrame(endFrame: CGRect?, duration: Double, curveRaw: UInt, isHiding: Bool) {
        if isHiding {
            keyboardOverlapFromBottom = 0
            applyKeyboardBottomOffset(animated: duration > 0, duration: duration, curveRaw: curveRaw)
            return
        }

        guard isViewVisible,
              view.window != nil,
              view.bounds.height > 0,
              isComposerOwningKeyboard() else {
            if keyboardOverlapFromBottom != 0 {
                keyboardOverlapFromBottom = 0
                applyKeyboardBottomOffset(animated: false)
            }
            return
        }

        guard let endFrame, endFrame.height > 0 else {
            keyboardOverlapFromBottom = 0
            applyKeyboardBottomOffset(animated: duration > 0, duration: duration, curveRaw: curveRaw)
            return
        }

        let localEnd: CGRect
        if let screenSpace = view.window?.screen.coordinateSpace {
            localEnd = view.convert(endFrame, from: screenSpace)
        } else {
            localEnd = view.convert(endFrame, from: nil)
        }
        let intersection = view.bounds.intersection(localEnd)
        let isDockedAtBottom = !intersection.isNull && !intersection.isEmpty && intersection.maxY >= view.bounds.maxY - 2
        keyboardOverlapFromBottom = isDockedAtBottom ? max(0, view.bounds.maxY - intersection.minY) : 0
        applyKeyboardBottomOffset(animated: duration > 0, duration: duration, curveRaw: curveRaw)
    }

    private func applyKeyboardBottomOffset(animated: Bool, duration: Double = 0, curveRaw: UInt = 7) {
        guard let composerBottomConstraint else { return }
        let liftAboveSafeArea = max(0, keyboardOverlapFromBottom - view.safeAreaInsets.bottom)
        let targetConstant = -(composerVerticalMargin + liftAboveSafeArea)
        let moved = abs(composerBottomConstraint.constant - targetConstant) > 0.5
        if moved {
            composerBottomConstraint.constant = targetConstant
            if view.window != nil {
                if animated, duration > 0 {
                    let options = UIView.AnimationOptions(rawValue: curveRaw << 16).union(.beginFromCurrentState)
                    UIView.animate(withDuration: duration, delay: 0, options: options) {
                        self.view.layoutIfNeeded()
                    }
                } else {
                    view.layoutIfNeeded()
                }
            }
        }
        if keyboardOverlapFromBottom <= 0.5, !isComposerOwningKeyboard(), composerBar.bounds.height > 1 {
            syncRestingContentBottomClearance(composerHeight: composerBar.bounds.height)
        }
        scheduleBottomInsetSync(immediateHide: keyboardOverlapFromBottom <= 0.5)
    }

    private func scheduleBottomInsetSync(immediateHide: Bool) {
        bottomInsetTask?.cancel()
        bottomInsetTask = nil
        if immediateHide {
            reportBottomInset(0)
            return
        }
        // Hold bottom-inset JS IPC while a 3rd-party keyboard (e.g. WeType) is still mid-boot at
        // the 75pt accessory dock bar; coalesce rapid 361 <-> 320 panel height transitions cleanly.
        guard keyboardOverlapFromBottom >= 120 else { return }
        bottomInsetTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            guard let self, !Task.isCancelled, self.keyboardOverlapFromBottom >= 120 else { return }
            let liftAboveSafeArea = max(0, self.keyboardOverlapFromBottom - self.view.safeAreaInsets.bottom)
            let extraComposer = ceil(self.composerBar.bounds.height) - self.restingComposerHeight
            self.reportBottomInset(max(0, liftAboveSafeArea + extraComposer))
        }
    }

    private func reportBottomInset(_ inset: CGFloat) {
        let clamped = max(0, inset.rounded())
        guard abs(lastReportedBottomInset - clamped) > 0.5 else { return }
        lastReportedBottomInset = clamped
        bridge?.onBottomInsetChange(clamped)
    }
}

/// Isolated editing flag observed ONLY by `RemoteIdentityHeader` so pausing the Avatar WKWebView
/// while the keyboard is up never re-evaluates `RemoteConversationView`, `PhoneTranscriptHost`,
/// or `NativeChatComposerBarView`.
@MainActor @Observable
final class ComposerEditingState {
    var isEditing = false
}

/// Direct UIKit responder & lifecycle controller for the iOS chat composer.
/// - Defers programmatic `becomeFirstResponder()` off SwiftUI transactions;
/// - Resigns cleanly on tab switch (`viewWillDisappear`), modal presentation, downward transcript
///   drag, and `didEnterBackground`;
/// - Defers Avatar `WKWebView` pause until after `keyboardDidShow` (or settle delay) so zero WebKit
///   JS IPC competes with 3rd-party IME `RTIInputSystemSession` handshakes during `beginEditing`;
/// - Never invokes timer-driven input-view reloads, responder resign/re-focus resets, or
///   `keyboardDidHide` auto-resigns that break 3rd-party keyboard extensions.
@MainActor
final class NativeComposerController {
    weak var textView: ComposerUITextView?
    weak var editingState: ComposerEditingState?
    private(set) var isFocused = false
    private(set) var lastKeyboardOverlap: CGFloat = 0
    private(set) var lastFocusBeganAt: ContinuousClock.Instant?

    /// Settle delays for pausing/resuming the Avatar WKWebView off the critical IME handshake window.
    var avatarPauseDelay: Duration = .milliseconds(400)
    var avatarResumeSettleDelay: Duration = .milliseconds(250)
    /// Upper bound for holding compose/avatar pause while a 75pt dock-only bar is shown (allows
    /// WeType to finish cold-booting to 361pt, while hardware/Bluetooth keyboards still settle cleanly).
    var dockBootMaxWait: Duration = .milliseconds(1500)

    private var pendingFocus: (active: Bool, moveCaretToEnd: Bool) = (false, false)
    private var focusGeneration: UInt64 = 0
    private var focusComposeTask: Task<Void, Never>?
    private var pendingComposeAction: (() -> Void)?
    private var editingStateTask: Task<Void, Never>?
    private let stallMonitor = FocusedMainThreadStallMonitor()
    nonisolated(unsafe) private var lifecycleObservers: [NSObjectProtocol] = []

    /// True when UIKit has presented only the 75pt accessory dock while a 3rd-party keyboard
    /// extension (e.g. WeType) is still cold-booting its full software keyboard panel.
    private var isMidDockOnlyKeyboardBoot: Bool {
        lastKeyboardOverlap > 0 && lastKeyboardOverlap < 120
    }

    init() {}

    deinit {
        let center = NotificationCenter.default
        for observer in lifecycleObservers {
            center.removeObserver(observer)
        }
    }

    func attach(_ view: ComposerUITextView) {
        if textView === view {
            if pendingFocus.active, view.window != nil {
                let moveEnd = pendingFocus.moveCaretToEnd
                pendingFocus = (false, false)
                scheduleFocus(on: view, moveCaretToEnd: moveEnd)
            }
            return
        }
        textView = view
        installLifecycleObserversIfNeeded()
        view.onWindowAttached = { [weak self, weak view] in
            guard let self, let view, self.pendingFocus.active else { return }
            let moveEnd = self.pendingFocus.moveCaretToEnd
            self.pendingFocus = (false, false)
            self.scheduleFocus(on: view, moveCaretToEnd: moveEnd)
        }
        if pendingFocus.active, view.window != nil {
            let moveEnd = pendingFocus.moveCaretToEnd
            pendingFocus = (false, false)
            scheduleFocus(on: view, moveCaretToEnd: moveEnd)
        }
    }

    func detach(_ view: ComposerUITextView) {
        guard textView === view else { return }
        cancelPendingFocus()
        cancelPendingComposeScroll()
        editingStateTask?.cancel()
        editingStateTask = nil
        textView = nil
        isFocused = false
        lastFocusBeganAt = nil
        stallMonitor.stop()
        removeLifecycleObservers()
    }

    func focus(moveCaretToEnd: Bool = false) {
        focusGeneration &+= 1
        guard let textView else {
            pendingFocus = (true, moveCaretToEnd)
            return
        }
        if textView.window == nil {
            pendingFocus = (true, moveCaretToEnd)
            return
        }
        pendingFocus = (false, false)
        scheduleFocus(on: textView, moveCaretToEnd: moveCaretToEnd)
    }

    func cancelPendingFocus() {
        focusGeneration &+= 1
        pendingFocus = (false, false)
    }

    func blur(reason: String = "explicit") {
        cancelPendingFocus()
        cancelPendingComposeScroll()
        guard let textView, textView.isFirstResponder else { return }
        KeyboardDiagnosticsLog.record("blur", details: "reason=\(reason) overlap=\(Int(lastKeyboardOverlap))")
        textView.resignFirstResponder()
    }

    /// Targeted drag-to-dismiss entrypoint used by `ChatWebCoordinator` instead of broadcasting
    /// global `UIApplication.sendAction(resignFirstResponder)`.
    func dismissFromTranscriptDrag() {
        blur(reason: "transcriptDrag")
    }

    func handleFocusChange(_ focused: Bool, onCompose: @escaping () -> Void) {
        isFocused = focused
        cancelPendingComposeScroll()
        if focused {
            lastFocusBeganAt = .now
            textView?.resetInputTelemetrySession()
            stallMonitor.start()
            let lang = textView?.textInputMode?.primaryLanguage ?? "nil"
            KeyboardDiagnosticsLog.record(
                "beginEditing",
                details: "overlap=\(Int(lastKeyboardOverlap)) lang=\(lang)"
            )
            // Defer Avatar WKWebView pause past the initial 3rd-party IME RTI handshake window
            // (or immediately once keyboardDidShow confirms the software keyboard is settled).
            scheduleEditingStateUpdate(focused: true, delay: avatarPauseDelay)
            // Wait until the iOS keyboard presentation settles before asking WKWebView to scroll
            // or prewarming network routes; if a 3rd-party keyboard is still mid-boot at the 75pt
            // dock bar, wait up to `dockBootMaxWait` (releasing early when didShow/didChange >= 120).
            pendingComposeAction = onCompose
            focusComposeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(320))
                guard !Task.isCancelled, let self, self.isFocused, self.textView?.isFirstResponder == true else { return }
                if self.isMidDockOnlyKeyboardBoot {
                    let extraWait = self.dockBootMaxWait
                    if extraWait > .zero {
                        try? await Task.sleep(for: extraWait)
                    }
                    guard !Task.isCancelled, self.isFocused, self.textView?.isFirstResponder == true else { return }
                }
                self.consumePendingComposeAction()
            }
        } else {
            lastFocusBeganAt = nil
            pendingComposeAction = nil
            stallMonitor.stop()
            KeyboardDiagnosticsLog.record("endEditing", details: "overlap=\(Int(lastKeyboardOverlap))")
            scheduleEditingStateUpdate(focused: false, delay: avatarResumeSettleDelay)
        }
    }

    private func consumePendingComposeAction() {
        guard let action = pendingComposeAction else { return }
        pendingComposeAction = nil
        action()
    }

    func cancelPendingComposeScroll() {
        focusComposeTask?.cancel()
        focusComposeTask = nil
        pendingComposeAction = nil
    }

    func resetEditingState() {
        editingStateTask?.cancel()
        editingStateTask = nil
        if editingState?.isEditing == true {
            editingState?.isEditing = false
        }
    }

    private func scheduleEditingStateUpdate(focused: Bool, delay: Duration) {
        editingStateTask?.cancel()
        editingStateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, self.isFocused == focused else { return }
            if focused, self.isMidDockOnlyKeyboardBoot {
                // Hold Avatar WKWebView JS IPC while WeType cold-boots at the 75pt dock bar,
                // with an upper-bound fallback for external hardware keyboards that remain at ~55-75pt.
                if self.dockBootMaxWait > .zero {
                    try? await Task.sleep(for: self.dockBootMaxWait)
                }
                guard !Task.isCancelled, self.isFocused == focused else { return }
            }
            if self.editingState?.isEditing != focused {
                self.editingState?.isEditing = focused
            }
        }
    }

    private func installLifecycleObserversIfNeeded() {
        guard lifecycleObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let willShow = center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] note in
            let endFrame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated { self?.handleKeyboardNotification(name: "willShow", endFrame: endFrame, isDidSettle: false, isDidHide: false) }
        }
        let didShow = center.addObserver(forName: UIResponder.keyboardDidShowNotification, object: nil, queue: .main) { [weak self] note in
            let endFrame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated { self?.handleKeyboardNotification(name: "didShow", endFrame: endFrame, isDidSettle: true, isDidHide: false) }
        }
        let willChange = center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
            let endFrame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated { self?.handleKeyboardNotification(name: "willChange", endFrame: endFrame, isDidSettle: false, isDidHide: false) }
        }
        let didChange = center.addObserver(forName: UIResponder.keyboardDidChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
            let endFrame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated { self?.handleKeyboardNotification(name: "didChange", endFrame: endFrame, isDidSettle: true, isDidHide: false) }
        }
        let willHide = center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] note in
            let endFrame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated { self?.handleKeyboardNotification(name: "willHide", endFrame: endFrame, isDidSettle: false, isDidHide: false) }
        }
        let didHide = center.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { [weak self] note in
            let endFrame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated { self?.handleKeyboardNotification(name: "didHide", endFrame: endFrame, isDidSettle: false, isDidHide: true) }
        }
        let inputMode = center.addObserver(forName: UITextInputMode.currentInputModeDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.textView != nil else { return }
                let lang = self.textView?.textInputMode?.primaryLanguage ?? "nil"
                KeyboardDiagnosticsLog.record("inputModeChange", details: "lang=\(lang) focused=\(self.isFocused) overlap=\(Int(self.lastKeyboardOverlap))")
            }
        }
        let didEnterBackground = center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // Cleanly tear down the RTI input session before another app claims the shared
                // 3rd-party keyboard extension process, preventing zombie firstResponder on return.
                self?.blur(reason: "didEnterBackground")
            }
        }
        lifecycleObservers = [willShow, didShow, willChange, didChange, willHide, didHide, inputMode, didEnterBackground]
    }

    private func removeLifecycleObservers() {
        guard !lifecycleObservers.isEmpty else { return }
        let center = NotificationCenter.default
        for observer in lifecycleObservers {
            center.removeObserver(observer)
        }
        lifecycleObservers.removeAll()
    }

    func handleKeyboardNotification(name: String, endFrame: CGRect?, isDidShow: Bool = false, isDidSettle: Bool = false, isDidHide: Bool) {
        guard let tv = textView else { return }
        let overlap = computeKeyboardOverlap(endFrame: endFrame)
        lastKeyboardOverlap = isDidHide ? 0 : overlap
        if let endFrame {
            KeyboardDiagnosticsLog.record(name, details: "endH=\(Int(endFrame.height)) overlap=\(Int(lastKeyboardOverlap)) firstResp=\(tv.isFirstResponder)")
        } else {
            KeyboardDiagnosticsLog.record(name, details: "end=nil overlap=\(Int(lastKeyboardOverlap)) firstResp=\(tv.isFirstResponder)")
        }
        // Pause Avatar WKWebView and fire deferred compose work once a full software keyboard has
        // finished presenting (via either didShow or didChangeFrame expansion from 75pt -> 361pt).
        if (isDidShow || isDidSettle), isFocused, lastKeyboardOverlap >= 120 {
            if editingState?.isEditing != true {
                editingStateTask?.cancel()
                editingStateTask = nil
                editingState?.isEditing = true
            }
            if tv.isFirstResponder {
                focusComposeTask?.cancel()
                focusComposeTask = nil
                consumePendingComposeAction()
            }
        }
    }

    private func computeKeyboardOverlap(endFrame: CGRect?) -> CGFloat {
        guard let endFrame, endFrame.height > 0 else { return 0 }
        guard let window = textView?.window else { return 0 }
        let localFrame = window.convert(endFrame, from: window.screen.coordinateSpace)
        let intersection = window.bounds.intersection(localFrame)
        guard !intersection.isNull, !intersection.isEmpty, intersection.maxY >= window.bounds.maxY - 2 else { return 0 }
        return max(0, window.bounds.maxY - intersection.minY)
    }

    /// Commits any in-flight IME marked text (e.g. Chinese Pinyin) right before sending so the
    /// final uncommitted syllable is never dropped when tapping Send.
    func commitPendingText() -> String {
        guard let textView else { return "" }
        if textView.markedTextRange != nil {
            textView.unmarkText()
        }
        textView.updatePlaceholderVisibility()
        return textView.text ?? ""
    }

    /// Defers programmatic `becomeFirstResponder()` to the next RunLoop turn so it never runs
    /// synchronously inside SwiftUI's `.onChange` / `didMoveToWindow` commit transaction,
    /// preventing `UIKeyboardTaskQueue` contention during tab transitions.
    private func scheduleFocus(on textView: ComposerUITextView, moveCaretToEnd: Bool) {
        focusGeneration &+= 1
        let gen = focusGeneration
        DispatchQueue.main.async { [weak self, weak textView] in
            guard let self, let textView, self.focusGeneration == gen, textView.window != nil else { return }
            self.applyFocus(to: textView, moveCaretToEnd: moveCaretToEnd)
        }
    }

    private func applyFocus(to textView: ComposerUITextView, moveCaretToEnd: Bool) {
        let wasFirstResponder = textView.isFirstResponder
        // Position the caret BEFORE `becomeFirstResponder()` so UIKit starts the keyboard /
        // IME session once with the final selection rather than issuing a mid-handshake
        // selection-change IPC to `UIKeyboardTaskQueue`.
        let endRange: NSRange? = (moveCaretToEnd && !wasFirstResponder && textView.markedTextRange == nil)
            ? NSRange(location: ((textView.text ?? "") as NSString).length, length: 0)
            : nil
        if let endRange, textView.selectedRange != endRange {
            textView.selectedRange = endRange
        }
        if !wasFirstResponder {
            _ = textView.becomeFirstResponder()
        }
        if let endRange {
            let gen = focusGeneration
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView, self.focusGeneration == gen, textView.window != nil else { return }
                let clampedEnd = min(endRange.location, ((textView.text ?? "") as NSString).length)
                textView.scrollRangeToVisible(NSRange(location: clampedEnd, length: 0))
            }
        }
    }
}

/// Stock-behavior TextKit 1 (`NSLayoutManager`) `UITextView` engineered for rock-solid CJK /
/// 3rd-party IME (WeType, Sogou, Apple Pinyin) composition and Paste:
/// - Explicitly opts into synchronous TextKit 1 (`NSLayoutManager`) to avoid TextKit 2 async
///   viewport / `markedTextRange` desynchronization on iOS 18–27;
/// - Zero custom `UIGestureRecognizer`s, zero gesture-delegate shadowing, zero
///   `closestPosition(to:)` hit-test overrides, and zero `contentOffset` mutations in `layoutSubviews`;
/// - Constrains horizontal `intrinsicContentSize` (`noIntrinsicMetric`) so long drafts always wrap
///   vertically inside the composer pill.
final class ComposerUITextView: UITextView {
    let placeholderLabel = UILabel()
    var onWindowAttached: (() -> Void)?
    var maxVisibleLines: Int = 5
    var minBoxHeight: CGFloat = 44
    var leadingInset: CGFloat = 4 {
        didSet {
            if abs(oldValue - leadingInset) > 0.5 {
                applyInsets()
                updatePlaceholderConstraints()
            }
        }
    }
    var targetBoxHeight: CGFloat = 44

    private var placeholderLeadingConstraint: NSLayoutConstraint?
    private var placeholderTopConstraint: NSLayoutConstraint?
    private var placeholderTrailingConstraint: NSLayoutConstraint?
    private var inputSessionBeganNs: UInt64 = 0
    private var lastTextInputNs: UInt64 = 0
    private var loggedFirstTextInput = false
    private var loggedFirstDeleteBackward = false

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: targetBoxHeight)
    }

    private static func makeTextKit1Stack() -> (NSTextStorage, NSLayoutManager, NSTextContainer) {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        return (storage, layoutManager, container)
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        if let textContainer {
            super.init(frame: frame, textContainer: textContainer)
        } else {
            let (storage, layoutManager, container) = Self.makeTextKit1Stack()
            super.init(frame: frame, textContainer: container)
            withExtendedLifetime((storage, layoutManager)) {}
        }
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        backgroundColor = .clear
        let scaledFont = Self.resolvedBodyFont()
        font = scaledFont
        adjustsFontForContentSizeCategory = true
        let ink = UIColor(named: "PhoneInk") ?? .label
        textColor = ink
        tintColor = ink
        allowsEditingTextAttributes = false
        if #available(iOS 18.0, *) {
            supportsAdaptiveImageGlyph = false
        }
        keyboardType = .default
        returnKeyType = .default
        autocorrectionType = .default
        spellCheckingType = .no
        if #available(iOS 17.0, *) {
            inlinePredictionType = .no
        }
        smartDashesType = .default
        smartQuotesType = .default

        // Keep `isScrollEnabled = true` permanently with bouncing disabled so TextKit never flips
        // scroll container modes mid-edit or on long pasted/dispatched drafts.
        isScrollEnabled = true
        bounces = false
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = true
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        contentInsetAdjustmentBehavior = .never
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        textContainer.lineFragmentPadding = 0
        textContainer.lineBreakMode = .byWordWrapping
        textContainer.widthTracksTextView = true
        applyInsets()

        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.font = scaledFont
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.textColor = (UIColor(named: "PhoneMuted") ?? .secondaryLabel).withAlphaComponent(0.75)
        placeholderLabel.numberOfLines = 1
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.isAccessibilityElement = false
        addSubview(placeholderLabel)

        let leading = placeholderLabel.leadingAnchor.constraint(equalTo: frameLayoutGuide.leadingAnchor, constant: textContainerInset.left)
        let top = placeholderLabel.topAnchor.constraint(equalTo: frameLayoutGuide.topAnchor, constant: textContainerInset.top)
        let trailing = placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: frameLayoutGuide.trailingAnchor, constant: -textContainerInset.right)
        placeholderLeadingConstraint = leading
        placeholderTopConstraint = top
        placeholderTrailingConstraint = trailing
        NSLayoutConstraint.activate([leading, top, trailing])

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: ComposerUITextView, _) in
            let updatedFont = Self.resolvedBodyFont()
            self.font = updatedFont
            self.placeholderLabel.font = updatedFont
            self.applyInsets()
            self.updatePlaceholderConstraints()
        }
    }

    private static func resolvedBodyFont() -> UIFont {
        let baseFont = UIFont.systemFont(ofSize: PhoneTextStyle.body.size, weight: .regular)
        return UIFontMetrics(forTextStyle: .body).scaledFont(for: baseFont)
    }

    override func paste(_ sender: Any?) {
        let beforeLen = textStorage.length
        KeyboardDiagnosticsLog.record("paste", details: "before=\(beforeLen) firstResp=\(isFirstResponder)")
        super.paste(sender)
    }

    func resetInputTelemetrySession() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        inputSessionBeganNs = nowNs
        lastTextInputNs = nowNs
        loggedFirstTextInput = false
        loggedFirstDeleteBackward = false
    }

    override func insertText(_ text: String) {
        recordTextInputTelemetry(event: "insertText", payloadLength: text.utf16.count)
        super.insertText(text)
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        recordTextInputTelemetry(event: "setMarkedText", payloadLength: markedText?.utf16.count ?? 0)
        super.setMarkedText(markedText, selectedRange: selectedRange)
    }

    override func deleteBackward() {
        recordTextInputTelemetry(event: "deleteBackward", payloadLength: 0)
        super.deleteBackward()
    }

    private func recordTextInputTelemetry(event: String, payloadLength: Int) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let baseline = lastTextInputNs > 0 ? lastTextInputNs : inputSessionBeganNs
        let gapMs = baseline > 0 ? (nowNs &- baseline) / 1_000_000 : 0
        lastTextInputNs = nowNs
        if !loggedFirstTextInput {
            loggedFirstTextInput = true
            let sinceFocusMs = inputSessionBeganNs > 0 ? (nowNs &- inputSessionBeganNs) / 1_000_000 : 0
            KeyboardDiagnosticsLog.record(event, details: "first=true len=\(payloadLength) sinceFocusMs=\(sinceFocusMs)")
        } else if event == "deleteBackward", !loggedFirstDeleteBackward {
            loggedFirstDeleteBackward = true
            KeyboardDiagnosticsLog.record(event, details: "first=true gapMs=\(gapMs)")
        } else if gapMs >= 1_500 {
            KeyboardDiagnosticsLog.record(event, details: "len=\(payloadLength) gapMs=\(gapMs)")
        }
    }

    private func applyInsets() {
        let lineHeight = ceil((font ?? .systemFont(ofSize: PhoneTextStyle.body.size)).lineHeight)
        let verticalSpace = max(0, minBoxHeight - lineHeight)
        let topInset = max(8, floor(verticalSpace / 2))
        let bottomInset = max(8, verticalSpace - topInset)
        textContainerInset = UIEdgeInsets(top: topInset, left: leadingInset, bottom: bottomInset, right: 4)
    }

    private func updatePlaceholderConstraints() {
        placeholderLeadingConstraint?.constant = textContainerInset.left
        placeholderTopConstraint?.constant = textContainerInset.top
        placeholderTrailingConstraint?.constant = -textContainerInset.right
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            onWindowAttached?()
        }
    }

    func updatePlaceholderVisibility() {
        let shouldHide = textStorage.length > 0
        if placeholderLabel.isHidden != shouldHide {
            placeholderLabel.isHidden = shouldHide
        }
    }

    func maxBoxHeight() -> CGFloat {
        let lineHeight = ceil((font ?? .systemFont(ofSize: PhoneTextStyle.body.size)).lineHeight)
        return ceil(lineHeight * CGFloat(maxVisibleLines) + textContainerInset.top + textContainerInset.bottom)
    }

    func fittedBoxHeight(forWidth width: CGFloat) -> CGFloat {
        guard width > 1, textStorage.length > 0 else { return minBoxHeight }
        let maxHeight = maxBoxHeight()
        let fitting = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return min(maxHeight, max(minBoxHeight, ceil(fitting)))
    }
}

/// Pure UIKit chat composer bar directly hosted inside `ChatKeyboardDockedViewController`.
/// Zero `UIHostingController` and zero `UIViewRepresentable` sit in the typing/IME path:
/// - Owns `ComposerUITextView`, `+` (`UIMenu` attachment picker), pure-UIKit horizontal attachment
///   strip, `mic` voice trigger (mounting `ChatVoiceInputView` ONLY while recording), and `send`;
/// - Drives dynamic 1..5-line height directly via a UIKit `NSLayoutConstraint`;
/// - Observes external draft revisions, attachments, focus requests, and voice state via
///   `withObservationTracking` on `@MainActor`.
@MainActor
final class NativeChatComposerBarView: UIView,
    UITextViewDelegate,
    UIDocumentPickerDelegate,
    UIImagePickerControllerDelegate,
    UINavigationControllerDelegate {

    let textView: ComposerUITextView
    var presentingViewController: (() -> UIViewController?)?

    private weak var store: RemoteTaskStore?
    private weak var controller: NativeComposerController?
    private weak var editingState: ComposerEditingState?
    private weak var bridge: ComposerHostBridge?
    private weak var earphone: EarphoneCaptureRuntime?
    private var prompt: String
    private var inputID: String
    private var sendID: String
    private var onSend: () -> Void

    // Fallback mode for standalone SwiftUI tests/previews without a RemoteTaskStore.
    private var fallbackExternalText: String = ""
    private var fallbackExternalRevision: UInt64 = 0
    private var readFallbackText: (() -> String)?
    private var onFallbackCommitText: ((String) -> Void)?
    private var directVoiceInputEnabled: Bool = true
    private var directDictate: (@Sendable ([Float]) async throws -> String)?
    private var directStopPlayback: () async -> Void = {}
    private var directOnCompose: () -> Void = {}
    private var directOnPreviewAttachment: ((AgentAttachment) -> Void)?
    private var directOnError: ((String) -> Void)?
    private var directFocusToken: UInt64 = 0

    // Pure UIKit subviews
    let pillGlassView = UIVisualEffectView(effect: nil)
    private let rootStack = UIStackView()
    private let replyPreviewContainer = UIView()
    private let replyAccentBar = UIView()
    private let replyIconView = UIImageView()
    private let replyHeaderLabel = UILabel()
    private let replyExcerptLabel = UILabel()
    private let replyCancelButton = UIButton(type: .system)
    private let attachmentScrollView = UIScrollView()
    private let attachmentStack = UIStackView()
    private var attachmentScrollHeightConstraint: NSLayoutConstraint!
    private let importingLabel = UILabel()
    private let inputRowView = UIView()
    private let attachButton = UIButton(type: .system)
    private let attachCircleView = UIView()
    private let attachIconView = UIImageView()
    private let micButton = UIButton(type: .system)
    private let sendButton = UIButton(type: .system)
    private let sendCircleView = UIView()
    private let sendIconView = UIImageView()
    private let voiceContainerView = UIView()
    private(set) var voiceHostController: UIHostingController<AnyView>?
    private let voiceFailureStack = UIStackView()
    private let voiceFailureLabel = UILabel()
    private let voiceSettingsButton = UIButton(type: .system)

    private var textViewHeightConstraint: NSLayoutConstraint!
    private var textViewLeadingToAttach: NSLayoutConstraint!
    private var textViewLeadingToRow: NSLayoutConstraint!

    // Draft / IME / observation state
    let voice: ChatVoiceInput
    private var lastSyncedText: String = ""
    private var lastStoreID: ObjectIdentifier?
    private var lastObservedExternalRevision: UInt64 = 0
    private var lastObservedFocusToken: UInt64 = 0
    private var lastObservedAttachmentSignature: [UUID] = []
    private var lastObservedReplyTo: ChatReplyReference?
    private var lastMeasuredTextWidth: CGFloat = 0
    private var lastHasStoreForAttachmentButton: Bool?
    private var lastSendButtonCanSend: Bool?
    private var lastShowsSendAction: Bool?
    private var hasConfiguredVoiceAudioHooks = false
    private weak var lastHookedEarphone: EarphoneCaptureRuntime?
    private var lastLoggedCharLen: Int = 0
    private var isImportingAttachments = false
    private var cameraRequest: Task<Void, Never>?
    private var cameraRequestID: UUID?
    private var wasMarkedTextActive = false
    private var lastLoggedTextChangeAt: ContinuousClock.Instant?
    private var observationGeneration: UInt64 = 0
    private var pendingObservationGeneration: UInt64?
    nonisolated(unsafe) private var backgroundObserver: NSObjectProtocol?

    init(
        store: RemoteTaskStore?,
        controller: NativeComposerController,
        editingState: ComposerEditingState? = nil,
        bridge: ComposerHostBridge? = nil,
        earphone: EarphoneCaptureRuntime? = nil,
        voice: ChatVoiceInput = ChatVoiceInput(),
        prompt: String = String(localized: "发消息给 MoMo"),
        inputID: String = "remote.input",
        sendID: String = "remote.send",
        initialFallbackText: String = "",
        readFallbackText: (() -> String)? = nil,
        onFallbackCommitText: ((String) -> Void)? = nil,
        onSend: @escaping () -> Void = {}
    ) {
        self.store = store
        self.controller = controller
        self.editingState = editingState
        self.bridge = bridge
        self.earphone = earphone
        self.voice = voice
        self.prompt = prompt
        self.inputID = inputID
        self.sendID = sendID
        self.fallbackExternalText = initialFallbackText
        self.readFallbackText = readFallbackText
        self.onFallbackCommitText = onFallbackCommitText
        self.onSend = onSend
        self.textView = ComposerUITextView()
        super.init(frame: .zero)

        configureHierarchy()
        configureVoiceAudioHooks()
        applyInitialTextAndState()
        installBackgroundObserver()
        controller.editingState = editingState
        controller.attach(textView)
        startObserving()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopObserving()
            cancelTransientInputs()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            controller?.attach(textView)
            startObserving()
            syncFromObservedSources()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = textView.bounds.width
        if width > 1, abs(width - lastMeasuredTextWidth) > 0.5 {
            lastMeasuredTextWidth = width
            updateTextViewHeightIfNeeded(forWidth: width)
        }
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
    }

    func cancelTransientInputs() {
        cameraRequest?.cancel()
        cameraRequest = nil
        cameraRequestID = nil
        voice.cancel()
        syncObservedControls()
    }

    func updateConfiguration(
        store: RemoteTaskStore?,
        controller: NativeComposerController,
        editingState: ComposerEditingState? = nil,
        bridge: ComposerHostBridge? = nil,
        earphone: EarphoneCaptureRuntime? = nil,
        prompt: String = String(localized: "发消息给 MoMo"),
        inputID: String = "remote.input",
        sendID: String = "remote.send",
        directFocusToken: UInt64 = 0,
        directVoiceInputEnabled: Bool = true,
        directDictate: (@Sendable ([Float]) async throws -> String)? = nil,
        directStopPlayback: @escaping () async -> Void = {},
        directOnCompose: @escaping () -> Void = {},
        directOnPreviewAttachment: ((AgentAttachment) -> Void)? = nil,
        directOnError: ((String) -> Void)? = nil,
        fallbackText: String? = nil,
        readFallbackText: (() -> String)? = nil,
        onFallbackCommitText: ((String) -> Void)? = nil,
        onSend: @escaping () -> Void
    ) {
        let previousStore = self.store
        let previousStoreID = lastStoreID
        let nextStoreID = store.map(ObjectIdentifier.init)
        let storeChanged = (previousStore !== store) || (previousStoreID != nextStoreID)

        let previousBridge = self.bridge
        let bridgeChanged = previousBridge !== bridge
        let previousController = self.controller
        self.store = store
        self.controller = controller
        self.editingState = editingState
        self.bridge = bridge
        self.earphone = earphone
        self.prompt = prompt
        self.inputID = inputID
        self.sendID = sendID
        self.directVoiceInputEnabled = directVoiceInputEnabled
        self.directDictate = directDictate
        self.directStopPlayback = directStopPlayback
        self.directOnCompose = directOnCompose
        self.directOnPreviewAttachment = directOnPreviewAttachment
        self.directOnError = directOnError
        if let readFallbackText {
            self.readFallbackText = readFallbackText
        }
        if let onFallbackCommitText {
            self.onFallbackCommitText = onFallbackCommitText
        }
        self.onSend = onSend

        configureVoiceAudioHooks()
        controller.editingState = editingState
        if previousController !== controller {
            previousController?.detach(textView)
            controller.attach(textView)
        }

        if textView.accessibilityIdentifier != inputID {
            textView.accessibilityIdentifier = inputID
        }
        if textView.placeholderLabel.text != prompt {
            textView.placeholderLabel.text = prompt
            textView.accessibilityLabel = prompt
        }
        if sendButton.accessibilityIdentifier != sendID {
            sendButton.accessibilityIdentifier = sendID
        }
        updateAttachmentButtonVisibility()

        if storeChanged {
            voice.cancel()
            lastStoreID = nextStoreID
            lastObservedExternalRevision = store?.draftExternalRevision ?? fallbackExternalRevision
            handleStoreScopeTransition(to: store)
        } else if store == nil, let fallbackText, fallbackText != fallbackExternalText {
            fallbackExternalText = fallbackText
            if textView.markedTextRange == nil, textView.text != fallbackText {
                applyExternalText(fallbackText)
            }
        }

        if bridgeChanged {
            lastObservedFocusToken = bridge?.focusRequestToken ?? directFocusToken
        }

        if bridge == nil, directFocusToken != self.directFocusToken {
            self.directFocusToken = directFocusToken
            if directFocusToken > 0 {
                controller.focus(moveCaretToEnd: true)
            }
        }

        if storeChanged || bridgeChanged {
            startObserving()
            syncFromObservedSources()
        } else {
            syncObservedControls()
        }
    }

    /// Commits any in-flight IME marked text, syncs to backing store, and optionally blurs.
    @discardableResult
    func flushComposerDraft(blur: Bool) -> String {
        let committed = controller?.commitPendingText() ?? {
            if textView.markedTextRange != nil { textView.unmarkText() }
            textView.updatePlaceholderVisibility()
            return textView.text ?? ""
        }()
        lastSyncedText = committed
        if let store {
            if store.draft != committed {
                store.setDraft(committed, fromUserTyping: true)
            }
        } else if fallbackExternalText != committed {
            fallbackExternalText = committed
            onFallbackCommitText?(committed)
        }
        if blur {
            controller?.blur()
        }
        updateSendButtonState()
        return committed
    }

    // MARK: - View Hierarchy & Styling

    private func configureHierarchy() {
        backgroundColor = .clear
        pillGlassView.translatesAutoresizingMaskIntoConstraints = false
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect(style: .regular)
            glass.isInteractive = true
            pillGlassView.effect = glass
            pillGlassView.cornerConfiguration = .capsule(maximumRadius: 26)
        } else {
            pillGlassView.effect = UIBlurEffect(style: .systemChromeMaterial)
            pillGlassView.clipsToBounds = true
            pillGlassView.layer.cornerRadius = 26
            pillGlassView.layer.cornerCurve = .continuous
        }
        addSubview(pillGlassView)

        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.axis = .vertical
        rootStack.alignment = .fill
        rootStack.spacing = 4
        pillGlassView.contentView.addSubview(rootStack)

        NSLayoutConstraint.activate([
            pillGlassView.topAnchor.constraint(equalTo: topAnchor),
            pillGlassView.leadingAnchor.constraint(equalTo: leadingAnchor),
            pillGlassView.trailingAnchor.constraint(equalTo: trailingAnchor),
            pillGlassView.bottomAnchor.constraint(equalTo: bottomAnchor),

            rootStack.topAnchor.constraint(equalTo: pillGlassView.contentView.topAnchor, constant: 4),
            rootStack.leadingAnchor.constraint(equalTo: pillGlassView.contentView.leadingAnchor, constant: 4),
            rootStack.trailingAnchor.constraint(equalTo: pillGlassView.contentView.trailingAnchor, constant: -4),
            rootStack.bottomAnchor.constraint(equalTo: pillGlassView.contentView.bottomAnchor, constant: -4),
        ])

        // 0. Pure UIKit iMessage-style reply quote preview banner
        configureReplyPreviewBanner()
        rootStack.addArrangedSubview(replyPreviewContainer)

        // 1. Pure UIKit horizontal attachment strip
        attachmentScrollView.translatesAutoresizingMaskIntoConstraints = false
        attachmentScrollView.showsHorizontalScrollIndicator = false
        attachmentScrollView.showsVerticalScrollIndicator = false
        attachmentScrollView.alwaysBounceHorizontal = false
        attachmentScrollView.backgroundColor = .clear
        attachmentScrollView.isHidden = true
        attachmentScrollHeightConstraint = attachmentScrollView.heightAnchor.constraint(equalToConstant: 120)
        attachmentScrollHeightConstraint.priority = UILayoutPriority(999)
        attachmentScrollHeightConstraint.isActive = true

        attachmentStack.translatesAutoresizingMaskIntoConstraints = false
        attachmentStack.axis = .horizontal
        attachmentStack.alignment = .center
        attachmentStack.spacing = 14
        attachmentStack.isLayoutMarginsRelativeArrangement = true
        attachmentStack.layoutMargins = UIEdgeInsets(top: 14, left: 12, bottom: 10, right: 16)
        attachmentScrollView.addSubview(attachmentStack)
        let attachmentStackHeight = attachmentStack.heightAnchor.constraint(equalTo: attachmentScrollView.frameLayoutGuide.heightAnchor)
        attachmentStackHeight.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            attachmentStack.topAnchor.constraint(equalTo: attachmentScrollView.contentLayoutGuide.topAnchor),
            attachmentStack.bottomAnchor.constraint(equalTo: attachmentScrollView.contentLayoutGuide.bottomAnchor),
            attachmentStack.leadingAnchor.constraint(equalTo: attachmentScrollView.contentLayoutGuide.leadingAnchor),
            attachmentStack.trailingAnchor.constraint(equalTo: attachmentScrollView.contentLayoutGuide.trailingAnchor),
            attachmentStackHeight,
        ])
        rootStack.addArrangedSubview(attachmentScrollView)

        // 2. Importing indicator label
        importingLabel.translatesAutoresizingMaskIntoConstraints = false
        importingLabel.text = String(localized: "正在读取附件…")
        importingLabel.font = Self.resolvedCaptionFont()
        importingLabel.adjustsFontForContentSizeCategory = true
        importingLabel.textAlignment = .center
        importingLabel.isHidden = true
        rootStack.addArrangedSubview(importingLabel)

        // 3. Main input row: [+] [ComposerUITextView] [mic] [send]
        inputRowView.translatesAutoresizingMaskIntoConstraints = false
        inputRowView.backgroundColor = .clear
        rootStack.addArrangedSubview(inputRowView)

        configureAttachButton()
        configureTextView()
        configureMicButton()
        configureSendButton()

        inputRowView.addSubview(attachButton)
        inputRowView.addSubview(textView)
        inputRowView.addSubview(micButton)
        inputRowView.addSubview(sendButton)

        textViewHeightConstraint = textView.heightAnchor.constraint(equalToConstant: textView.minBoxHeight)
        textViewHeightConstraint.priority = UILayoutPriority(999)
        textViewLeadingToAttach = textView.leadingAnchor.constraint(equalTo: attachButton.trailingAnchor, constant: 2)
        textViewLeadingToRow = textView.leadingAnchor.constraint(equalTo: inputRowView.leadingAnchor)
        let inputRowMinHeight = inputRowView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        inputRowMinHeight.priority = UILayoutPriority(999)

        // Single shared trailing 44×44 slot: microphone when empty, send button once text or attachments exist.
        // Keeping both anchored to the exact same trailing frame avoids any horizontal text reflow during IME input.
        NSLayoutConstraint.activate([
            attachButton.leadingAnchor.constraint(equalTo: inputRowView.leadingAnchor),
            attachButton.bottomAnchor.constraint(equalTo: inputRowView.bottomAnchor),
            attachButton.widthAnchor.constraint(equalToConstant: 44),
            attachButton.heightAnchor.constraint(equalToConstant: 44),

            textView.topAnchor.constraint(equalTo: inputRowView.topAnchor),
            textView.bottomAnchor.constraint(equalTo: inputRowView.bottomAnchor),
            textView.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -4),
            textViewHeightConstraint,

            micButton.trailingAnchor.constraint(equalTo: inputRowView.trailingAnchor),
            micButton.bottomAnchor.constraint(equalTo: inputRowView.bottomAnchor),
            micButton.widthAnchor.constraint(equalToConstant: 44),
            micButton.heightAnchor.constraint(equalToConstant: 44),

            sendButton.trailingAnchor.constraint(equalTo: inputRowView.trailingAnchor),
            sendButton.bottomAnchor.constraint(equalTo: inputRowView.bottomAnchor),
            sendButton.widthAnchor.constraint(equalToConstant: 44),
            sendButton.heightAnchor.constraint(equalToConstant: 44),

            inputRowMinHeight,
        ])
        updateAttachmentButtonVisibility()

        // 4. Voice overlay container (empty & hidden unless voice.isActive)
        voiceContainerView.translatesAutoresizingMaskIntoConstraints = false
        voiceContainerView.backgroundColor = .clear
        let voiceMinHeight = voiceContainerView.heightAnchor.constraint(greaterThanOrEqualToConstant: 88)
        voiceMinHeight.priority = UILayoutPriority(999)
        voiceMinHeight.isActive = true
        voiceContainerView.isHidden = true
        rootStack.addArrangedSubview(voiceContainerView)

        // 5. Voice failure banner
        voiceFailureStack.translatesAutoresizingMaskIntoConstraints = false
        voiceFailureStack.axis = .horizontal
        voiceFailureStack.alignment = .top
        voiceFailureStack.spacing = 8
        voiceFailureStack.isLayoutMarginsRelativeArrangement = true
        voiceFailureStack.layoutMargins = UIEdgeInsets(top: 0, left: 12, bottom: 8, right: 12)
        voiceFailureStack.isHidden = true
        voiceFailureStack.accessibilityIdentifier = "assistant.voice.failure"

        voiceFailureLabel.font = Self.resolvedCaptionFont()
        voiceFailureLabel.adjustsFontForContentSizeCategory = true
        voiceFailureLabel.numberOfLines = 0
        voiceFailureLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        applyVoiceSettingsButtonConfiguration()
        voiceSettingsButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        voiceSettingsButton.addAction(UIAction { _ in
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        }, for: .touchUpInside)
        voiceSettingsButton.isHidden = true

        voiceFailureStack.addArrangedSubview(voiceFailureLabel)
        voiceFailureStack.addArrangedSubview(voiceSettingsButton)
        rootStack.addArrangedSubview(voiceFailureStack)

        applyPalette()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) { (self: NativeChatComposerBarView, _) in
            self.applyPalette()
            self.applyDynamicTypeMetrics()
            self.rebuildAttachmentStrip(attachments: self.store?.draftAttachments ?? [])
        }
    }

    private func configureReplyPreviewBanner() {
        replyPreviewContainer.translatesAutoresizingMaskIntoConstraints = false
        replyPreviewContainer.layer.cornerRadius = 14
        replyPreviewContainer.layer.cornerCurve = .continuous
        replyPreviewContainer.clipsToBounds = true
        replyPreviewContainer.isHidden = true
        replyPreviewContainer.accessibilityIdentifier = "assistant.reply.preview"

        replyAccentBar.translatesAutoresizingMaskIntoConstraints = false
        replyAccentBar.layer.cornerRadius = 1.25
        replyAccentBar.isUserInteractionEnabled = false

        replyIconView.translatesAutoresizingMaskIntoConstraints = false
        replyIconView.image = UIImage(
            systemName: "arrowshape.turn.up.left.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        )
        replyIconView.setContentHuggingPriority(.required, for: .horizontal)
        replyIconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        replyIconView.isUserInteractionEnabled = false

        replyHeaderLabel.font = Self.resolvedReplyHeaderFont()
        replyHeaderLabel.adjustsFontForContentSizeCategory = true
        replyHeaderLabel.numberOfLines = 1

        replyExcerptLabel.font = Self.resolvedCaptionFont()
        replyExcerptLabel.adjustsFontForContentSizeCategory = true
        replyExcerptLabel.numberOfLines = 1
        replyExcerptLabel.lineBreakMode = .byTruncatingTail

        let headerRow = UIStackView(arrangedSubviews: [replyIconView, replyHeaderLabel])
        headerRow.axis = .horizontal
        headerRow.alignment = .center
        headerRow.spacing = 4

        let textStack = UIStackView(arrangedSubviews: [headerRow, replyExcerptLabel])
        textStack.axis = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1.5
        textStack.translatesAutoresizingMaskIntoConstraints = false

        replyCancelButton.translatesAutoresizingMaskIntoConstraints = false
        replyCancelButton.setImage(
            UIImage(systemName: "xmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)),
            for: .normal
        )
        replyCancelButton.accessibilityLabel = String(localized: "取消回复", bundle: AppLanguage.resourceBundle)
        replyCancelButton.accessibilityIdentifier = "assistant.reply.cancel"
        replyCancelButton.addAction(UIAction { [weak self] _ in
            self?.store?.cancelReply()
        }, for: .touchUpInside)

        replyPreviewContainer.addSubview(replyAccentBar)
        replyPreviewContainer.addSubview(textStack)
        replyPreviewContainer.addSubview(replyCancelButton)

        NSLayoutConstraint.activate([
            replyAccentBar.leadingAnchor.constraint(equalTo: replyPreviewContainer.leadingAnchor, constant: 10),
            replyAccentBar.topAnchor.constraint(equalTo: replyPreviewContainer.topAnchor, constant: 8),
            replyAccentBar.bottomAnchor.constraint(equalTo: replyPreviewContainer.bottomAnchor, constant: -8),
            replyAccentBar.widthAnchor.constraint(equalToConstant: 2.5),

            textStack.leadingAnchor.constraint(equalTo: replyAccentBar.trailingAnchor, constant: 8),
            textStack.trailingAnchor.constraint(equalTo: replyCancelButton.leadingAnchor, constant: -4),
            textStack.topAnchor.constraint(equalTo: replyPreviewContainer.topAnchor, constant: 7),
            textStack.bottomAnchor.constraint(equalTo: replyPreviewContainer.bottomAnchor, constant: -7),

            replyCancelButton.trailingAnchor.constraint(equalTo: replyPreviewContainer.trailingAnchor, constant: -4),
            replyCancelButton.centerYAnchor.constraint(equalTo: replyPreviewContainer.centerYAnchor),
            replyCancelButton.widthAnchor.constraint(equalToConstant: 34),
            replyCancelButton.heightAnchor.constraint(equalToConstant: 34),
        ])
    }

    private static func resolvedReplyHeaderFont() -> UIFont {
        UIFontMetrics(forTextStyle: .caption2).scaledFont(for: .systemFont(ofSize: 11.5, weight: .semibold))
    }

    private static func resolvedCaptionFont() -> UIFont {
        UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: PhoneTextStyle.caption.size))
    }

    private func applyVoiceSettingsButtonConfiguration() {
        let captionFont = Self.resolvedCaptionFont()
        var settingsConfig = UIButton.Configuration.plain()
        settingsConfig.contentInsets = .zero
        settingsConfig.title = String(localized: "打开设置")
        settingsConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var updated = incoming
            updated.font = captionFont
            return updated
        }
        voiceSettingsButton.configuration = settingsConfig
    }

    private func applyDynamicTypeMetrics() {
        let captionFont = Self.resolvedCaptionFont()
        replyHeaderLabel.font = Self.resolvedReplyHeaderFont()
        replyExcerptLabel.font = captionFont
        importingLabel.font = captionFont
        voiceFailureLabel.font = captionFont
        applyVoiceSettingsButtonConfiguration()
        lastMeasuredTextWidth = 0
        updateTextViewHeightIfNeeded()
        invalidateIntrinsicContentSize()
    }

    private func configureAttachButton() {
        attachButton.translatesAutoresizingMaskIntoConstraints = false
        attachButton.showsMenuAsPrimaryAction = true
        attachButton.menu = buildAttachmentMenu()
        attachButton.accessibilityLabel = String(localized: "拍照或添加照片和文件")
        attachButton.accessibilityIdentifier = "assistant.attachments"

        attachCircleView.translatesAutoresizingMaskIntoConstraints = false
        attachCircleView.isUserInteractionEnabled = false
        attachCircleView.layer.cornerRadius = 16
        attachCircleView.layer.cornerCurve = .continuous
        attachButton.addSubview(attachCircleView)

        attachIconView.image = UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium, scale: .medium))
        attachIconView.translatesAutoresizingMaskIntoConstraints = false
        attachIconView.isUserInteractionEnabled = false
        attachCircleView.addSubview(attachIconView)

        NSLayoutConstraint.activate([
            attachCircleView.centerXAnchor.constraint(equalTo: attachButton.centerXAnchor),
            attachCircleView.centerYAnchor.constraint(equalTo: attachButton.centerYAnchor),
            attachCircleView.widthAnchor.constraint(equalToConstant: 32),
            attachCircleView.heightAnchor.constraint(equalToConstant: 32),
            attachIconView.centerXAnchor.constraint(equalTo: attachCircleView.centerXAnchor),
            attachIconView.centerYAnchor.constraint(equalTo: attachCircleView.centerYAnchor),
        ])
    }

    private func buildAttachmentMenu() -> UIMenu {
        let cameraAction = UIAction(title: String(localized: "拍照"), image: UIImage(systemName: "camera")) { [weak self] _ in
            self?.openCamera()
        }
        cameraAction.accessibilityIdentifier = "assistant.attachments.camera"
        let photosAction = UIAction(title: String(localized: "照片图库"), image: UIImage(systemName: "photo.on.rectangle")) { [weak self] _ in
            self?.openPhotoLibrary()
        }
        let filesAction = UIAction(title: String(localized: "选择文件"), image: UIImage(systemName: "doc")) { [weak self] _ in
            self?.openDocumentPicker()
        }
        return UIMenu(children: [cameraAction, photosAction, filesAction])
    }

    private func configureTextView() {
        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.accessibilityIdentifier = inputID
        textView.accessibilityLabel = prompt
        textView.placeholderLabel.text = prompt
        textView.delegate = self
    }

    private func configureMicButton() {
        micButton.translatesAutoresizingMaskIntoConstraints = false
        let config = UIImage.SymbolConfiguration(pointSize: 16.5, weight: .medium, scale: .medium)
        micButton.setImage(UIImage(systemName: "mic.fill", withConfiguration: config), for: .normal)
        micButton.accessibilityLabel = String(localized: "语音输入")
        micButton.accessibilityIdentifier = "assistant.voice.start"
        micButton.addAction(UIAction { [weak self] _ in
            self?.startVoiceInput()
        }, for: .touchUpInside)
    }

    private func configureSendButton() {
        sendButton.translatesAutoresizingMaskIntoConstraints = false
        sendButton.accessibilityLabel = String(localized: "发送给 MoMo")
        sendButton.accessibilityIdentifier = sendID
        sendButton.addAction(UIAction { [weak self] _ in
            self?.handleSendTap()
        }, for: .touchUpInside)

        sendCircleView.translatesAutoresizingMaskIntoConstraints = false
        sendCircleView.isUserInteractionEnabled = false
        sendCircleView.layer.cornerRadius = 16
        sendCircleView.layer.cornerCurve = .continuous
        sendButton.addSubview(sendCircleView)

        sendIconView.translatesAutoresizingMaskIntoConstraints = false
        sendIconView.isUserInteractionEnabled = false
        sendIconView.image = UIImage(systemName: "arrow.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))
        sendCircleView.addSubview(sendIconView)

        NSLayoutConstraint.activate([
            sendCircleView.centerXAnchor.constraint(equalTo: sendButton.centerXAnchor),
            sendCircleView.centerYAnchor.constraint(equalTo: sendButton.centerYAnchor),
            sendCircleView.widthAnchor.constraint(equalToConstant: 32),
            sendCircleView.heightAnchor.constraint(equalToConstant: 32),
            sendIconView.centerXAnchor.constraint(equalTo: sendCircleView.centerXAnchor),
            sendIconView.centerYAnchor.constraint(equalTo: sendCircleView.centerYAnchor),
        ])
    }

    private func updateAttachmentButtonVisibility() {
        let hasStore = store != nil
        guard lastHasStoreForAttachmentButton != hasStore else { return }
        lastHasStoreForAttachmentButton = hasStore
        attachButton.isHidden = !hasStore
        textViewLeadingToAttach.isActive = hasStore
        textViewLeadingToRow.isActive = !hasStore
        textView.leadingInset = hasStore ? 4 : 16
    }

    private func applyPalette() {
        lastSendButtonCanSend = nil
        let ink = UIColor(named: "PhoneInk") ?? .label
        let muted = UIColor(named: "PhoneMuted") ?? .secondaryLabel

        tintColor = ink
        attachButton.tintColor = ink
        attachIconView.tintColor = ink
        attachCircleView.backgroundColor = .clear
        replyPreviewContainer.backgroundColor = ink.withAlphaComponent(0.055)
        replyAccentBar.backgroundColor = ink.withAlphaComponent(0.45)
        replyIconView.tintColor = muted
        replyHeaderLabel.textColor = ink.withAlphaComponent(0.78)
        replyExcerptLabel.textColor = muted
        replyCancelButton.tintColor = muted.withAlphaComponent(0.72)
        micButton.tintColor = ink
        importingLabel.textColor = muted
        voiceFailureLabel.textColor = muted
        voiceSettingsButton.tintColor = ink
        textView.textColor = ink
        textView.tintColor = ink
        textView.placeholderLabel.textColor = muted
        updateSendButtonState()
    }

    private func configureVoiceAudioHooks() {
        if hasConfiguredVoiceAudioHooks, lastHookedEarphone === earphone { return }
        hasConfiguredVoiceAudioHooks = true
        lastHookedEarphone = earphone
        let earphone = self.earphone
        voice.sessionWillActivate = { await earphone?.yieldAudioSession() }
        voice.sessionDidDeactivate = { earphone?.reclaimAudioSession() }
    }

    private func installBackgroundObserver() {
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.voice.cancel()
                self?.syncObservedControls()
            }
        }
    }

    // MARK: - Initial Sync & Observation

    private func applyInitialTextAndState() {
        let initial = store?.draft ?? fallbackExternalText
        lastStoreID = store.map(ObjectIdentifier.init)
        lastObservedExternalRevision = store?.draftExternalRevision ?? fallbackExternalRevision
        lastObservedFocusToken = bridge?.focusRequestToken ?? directFocusToken
        textView.text = initial
        lastSyncedText = initial
        textView.updatePlaceholderVisibility()
        syncObservedControls()
        updateSendButtonState()
    }

    private func startObserving() {
        observationGeneration &+= 1
        pendingObservationGeneration = nil
        let gen = observationGeneration
        registerObservationPass(generation: gen)
    }

    private func stopObserving() {
        observationGeneration &+= 1
        pendingObservationGeneration = nil
    }

    private func registerObservationPass(generation: UInt64) {
        guard generation == observationGeneration else { return }
        withObservationTracking {
            _ = store?.draftExternalRevision
            _ = store?.draftAttachments
            _ = store?.draftReplyTo
            _ = bridge?.focusRequestToken
            _ = bridge?.voiceInputEnabled
            _ = voice.isActive
            _ = voice.failure
            _ = voice.permissionDenied
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.observationGeneration == generation else { return }
                    self.scheduleObservedSync(generation: generation)
                }
            }
        }
    }

    private func scheduleObservedSync(generation: UInt64) {
        guard pendingObservationGeneration != generation else { return }
        pendingObservationGeneration = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.observationGeneration == generation else { return }
            self.pendingObservationGeneration = nil
            self.syncFromObservedSources()
            self.registerObservationPass(generation: generation)
        }
    }

    private func syncFromObservedSources() {
        if let store {
            let rev = store.draftExternalRevision
            if rev != lastObservedExternalRevision {
                lastObservedExternalRevision = rev
                let external = store.draft
                // Preserve active Chinese Pinyin composition if an external revision fired without
                // changing the committed draft text (e.g. attaching a recording reference mid-syllable,
                // even when starting from an empty draft).
                if textView.markedTextRange != nil, external == lastSyncedText {
                    // Keep active marked text intact.
                } else if textView.text != external {
                    applyExternalText(external)
                }
            }
        }

        if let bridge {
            let token = bridge.focusRequestToken
            if token != lastObservedFocusToken {
                lastObservedFocusToken = token
                if token > 0 {
                    controller?.focus(moveCaretToEnd: true)
                }
            }
        }

        syncObservedControls()
    }

    private func handleStoreScopeTransition(to newStore: RemoteTaskStore?) {
        let external = newStore?.draft ?? fallbackExternalText
        let current = textView.text ?? ""
        if current.isEmpty && !external.isEmpty {
            applyExternalText(external)
        } else if !current.isEmpty {
            if textView.markedTextRange == nil {
                lastSyncedText = current
                if current != external {
                    newStore?.setDraft(current, fromUserTyping: true)
                }
            } else {
                // Keep lastSyncedText aligned with the replacement store's committed draft while
                // Chinese IME composition is uncommitted so ending editing commits cleanly.
                lastSyncedText = external
            }
        }
        rebuildAttachmentStrip(attachments: newStore?.draftAttachments ?? [])
        syncReplyPreview(replyTo: newStore?.draftReplyTo)
        updateSendButtonState()
    }

    private func applyExternalText(_ external: String) {
        if textView.markedTextRange != nil {
            textView.unmarkText()
        }
        wasMarkedTextActive = false
        textView.text = external
        lastSyncedText = external
        textView.updatePlaceholderVisibility()
        if external.isEmpty, textView.contentOffset != .zero {
            textView.setContentOffset(.zero, animated: false)
        }
        lastMeasuredTextWidth = 0
        updateTextViewHeightIfNeeded()
        updateSendButtonState()
    }

    private func syncReplyPreview(replyTo: ChatReplyReference?) {
        let validReply = (replyTo?.isValid == true) ? replyTo : nil
        guard validReply != lastObservedReplyTo || (validReply == nil) != replyPreviewContainer.isHidden else { return }
        lastObservedReplyTo = validReply
        if let reply = validReply {
            replyHeaderLabel.text = reply.composerBannerTitle
            replyExcerptLabel.text = reply.excerpt
            replyPreviewContainer.isHidden = false
        } else {
            replyPreviewContainer.isHidden = true
        }
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        superview?.setNeedsLayout()
    }

    private func syncObservedControls() {
        syncReplyPreview(replyTo: store?.draftReplyTo)
        let attachments = store?.draftAttachments ?? []
        let signature = attachments.map(\.id)
        if signature != lastObservedAttachmentSignature {
            lastObservedAttachmentSignature = signature
            rebuildAttachmentStrip(attachments: attachments)
        }
        let wasImportingHidden = importingLabel.isHidden
        importingLabel.isHidden = !isImportingAttachments
        if wasImportingHidden != importingLabel.isHidden {
            invalidateIntrinsicContentSize()
        }

        let voiceEnabled = bridge?.voiceInputEnabled ?? directVoiceInputEnabled
        if !voiceEnabled, voice.isActive {
            voice.cancel()
        }
        micButton.isEnabled = voiceEnabled && !isImportingAttachments && cameraRequest == nil

        let atAttachmentLimit = attachments.count >= AgentAttachment.maxAttachmentCount
        attachButton.isEnabled = !isImportingAttachments && cameraRequest == nil && !atAttachmentLimit
        attachCircleView.alpha = attachButton.isEnabled ? 1.0 : 0.45

        syncVoiceOverlay()
        syncVoiceFailureBanner()
        updateSendButtonState()
    }

    private func syncVoiceOverlay() {
        let wasVoiceHidden = voiceContainerView.isHidden
        if voice.isActive {
            inputRowView.isHidden = true
            voiceContainerView.isHidden = false
            if voiceHostController == nil {
                let host = UIHostingController(rootView: AnyView(ChatVoiceInputView(voice: voice).buttonStyle(.plain)))
                host.safeAreaRegions = []
                host.view.backgroundColor = .clear
                host.view.translatesAutoresizingMaskIntoConstraints = false
                if let parent = resolveOwningViewController() {
                    parent.addChild(host)
                    voiceContainerView.addSubview(host.view)
                    host.didMove(toParent: parent)
                } else {
                    voiceContainerView.addSubview(host.view)
                }
                NSLayoutConstraint.activate([
                    host.view.topAnchor.constraint(equalTo: voiceContainerView.topAnchor),
                    host.view.leadingAnchor.constraint(equalTo: voiceContainerView.leadingAnchor),
                    host.view.trailingAnchor.constraint(equalTo: voiceContainerView.trailingAnchor),
                    host.view.bottomAnchor.constraint(equalTo: voiceContainerView.bottomAnchor),
                ])
                voiceHostController = host
            }
        } else {
            if let host = voiceHostController {
                host.willMove(toParent: nil)
                host.view.removeFromSuperview()
                host.removeFromParent()
                voiceHostController = nil
            }
            voiceContainerView.isHidden = true
            inputRowView.isHidden = false
        }
        if wasVoiceHidden != voiceContainerView.isHidden {
            invalidateIntrinsicContentSize()
        }
    }

    private func syncVoiceFailureBanner() {
        let wasHidden = voiceFailureStack.isHidden
        if let failure = voice.failure {
            voiceFailureLabel.text = failure
            voiceSettingsButton.isHidden = !voice.permissionDenied
            voiceFailureStack.isHidden = false
        } else {
            voiceFailureStack.isHidden = true
        }
        if wasHidden != voiceFailureStack.isHidden {
            invalidateIntrinsicContentSize()
        }
    }

    private func hasNonWhitespaceText() -> Bool {
        if let marked = textView.markedTextRange,
           let composing = textView.text(in: marked),
           Self.hasContent(composing) {
            return true
        }
        return Self.hasContent(textView.text ?? "")
    }

    private static func hasContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    private func updateSendButtonState() {
        let hasText = hasNonWhitespaceText()
        let hasAttachments = !(store?.draftAttachments.isEmpty ?? true)
        let showsSendAction = (hasText || hasAttachments) && !voice.isActive
        let canSend = showsSendAction && !isImportingAttachments

        let modeChanged = lastShowsSendAction != showsSendAction
        let canSendChanged = lastSendButtonCanSend != canSend
        guard modeChanged || canSendChanged else { return }

        let shouldAnimateSwap = modeChanged
            && lastShowsSendAction != nil
            && window != nil
            && !UIAccessibility.isReduceMotionEnabled

        lastShowsSendAction = showsSendAction
        lastSendButtonCanSend = canSend

        sendButton.isHidden = !showsSendAction
        micButton.isHidden = showsSendAction
        sendButton.isEnabled = canSend

        let ink = UIColor(named: "PhoneInk") ?? .label
        let canvas = UIColor(named: "PhoneBackground") ?? .systemBackground
        let muted = UIColor(named: "PhoneMuted") ?? .secondaryLabel
        sendCircleView.backgroundColor = ink.withAlphaComponent(canSend ? 1.0 : 0.18)
        sendIconView.tintColor = canSend ? canvas : muted

        if shouldAnimateSwap {
            let incomingView: UIView = showsSendAction ? sendCircleView : micButton
            incomingView.alpha = 0
            incomingView.transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
            UIView.animate(
                withDuration: 0.18,
                delay: 0,
                usingSpringWithDamping: 0.82,
                initialSpringVelocity: 0.2,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                incomingView.alpha = 1
                incomingView.transform = .identity
            }
        } else {
            sendCircleView.alpha = 1
            sendCircleView.transform = .identity
            micButton.alpha = 1
            micButton.transform = .identity
        }
    }

    func prepareHeightForContainerWidth(_ containerWidth: CGFloat) {
        guard containerWidth > 1 else { return }
        let pillPadding: CGFloat = 8
        let trailingControls: CGFloat = 44 + 4
        let leadingControls: CGFloat = store != nil ? (44 + 2) : 0
        let textWidth = max(1, containerWidth - pillPadding - leadingControls - trailingControls)
        updateTextViewHeightIfNeeded(forWidth: textWidth)
    }

    private func updateTextViewHeightIfNeeded(forWidth explicitWidth: CGFloat? = nil) {
        let width = explicitWidth ?? textView.bounds.width
        guard width > 1 else { return }
        let clamped = textView.fittedBoxHeight(forWidth: width)
        textView.targetBoxHeight = clamped
        guard abs(textViewHeightConstraint.constant - clamped) > 0.5 else { return }
        textViewHeightConstraint.constant = clamped
        textView.invalidateIntrinsicContentSize()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        superview?.setNeedsLayout()
    }

    // MARK: - UITextViewDelegate (Strict markedTextRange Isolation)

    func textViewDidBeginEditing(_ textView: UITextView) {
        ChatHaptics.prepareForSend()
        controller?.handleFocusChange(true) { [weak self] in
            guard let self else { return }
            if let bridge = self.bridge {
                bridge.onCompose()
            } else {
                self.directOnCompose()
            }
        }
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        if textView.markedTextRange != nil {
            textView.unmarkText()
        }
        wasMarkedTextActive = false
        let current = textView.text ?? ""
        if current != lastSyncedText {
            lastSyncedText = current
            commitDraftToBackingStore(current)
        }
        self.textView.updatePlaceholderVisibility()
        updateSendButtonState()
        controller?.handleFocusChange(false, onCompose: {})
        bridge?.onEndEditing()
    }

    func textViewDidChange(_ textView: UITextView) {
        self.textView.updatePlaceholderVisibility()

        let isMarked = textView.markedTextRange != nil
        let charLen = textView.textStorage.length
        if isMarked && !wasMarkedTextActive {
            KeyboardDiagnosticsLog.record("markedBegin", details: "len=\(charLen)")
        } else if !isMarked && wasMarkedTextActive {
            KeyboardDiagnosticsLog.record("markedCommit", details: "len=\(charLen)")
        } else {
            let now = ContinuousClock.now
            let jumped = abs(charLen - lastLoggedCharLen) >= 4
            let shouldLog = charLen == 0
                || jumped
                || lastLoggedTextChangeAt == nil
                || lastLoggedTextChangeAt!.duration(to: now) >= .seconds(1)
            if shouldLog {
                lastLoggedTextChangeAt = now
                lastLoggedCharLen = charLen
                KeyboardDiagnosticsLog.record("textChange", details: "len=\(charLen) marked=\(isMarked)")
            }
        }
        wasMarkedTextActive = isMarked

        // Pure UIKit AutoLayout height & Send button update — zero SwiftUI work and zero setNeedsLayout().
        updateTextViewHeightIfNeeded()
        updateSendButtonState()

        // Golden CJK IME rule: NEVER bridge text or mutate external stores while markedTextRange != nil.
        guard !isMarked else { return }

        let current = textView.text ?? ""
        if current != lastSyncedText {
            lastSyncedText = current
            commitDraftToBackingStore(current)
        }
    }

    private func commitDraftToBackingStore(_ committed: String) {
        if let store {
            store.setDraft(committed, fromUserTyping: true)
        } else {
            fallbackExternalText = committed
            onFallbackCommitText?(committed)
        }
    }

    // MARK: - Actions (Send / Voice / Attachments)

    private func handleSendTap() {
        let finalText = flushComposerDraft(blur: false)
        let finalLen = (finalText as NSString).length
        onSend()
        let liveText = textView.text ?? ""
        let liveLen = (liveText as NSString).length
        var preservedLen = 0
        if let store {
            if store.draft.isEmpty,
               !finalText.isEmpty,
               liveText.hasPrefix(finalText),
               liveText.count > finalText.count {
                // Preserve any trailing characters appended by a 3rd-party IME (e.g. WeType)
                // during send instead of blindly wiping textView.text to "".
                let trailing = String(liveText.dropFirst(finalText.count))
                preservedLen = (trailing as NSString).length
                applyExternalText(trailing)
                commitDraftToBackingStore(trailing)
            } else if store.draft != liveText {
                applyExternalText(store.draft)
            }
            lastObservedExternalRevision = store.draftExternalRevision
        } else {
            let latestFallback = readFallbackText?() ?? fallbackExternalText
            fallbackExternalText = latestFallback
            if latestFallback.isEmpty,
               !finalText.isEmpty,
               liveText.hasPrefix(finalText),
               liveText.count > finalText.count {
                let trailing = String(liveText.dropFirst(finalText.count))
                preservedLen = (trailing as NSString).length
                applyExternalText(trailing)
                commitDraftToBackingStore(trailing)
            } else if latestFallback != liveText {
                applyExternalText(latestFallback)
            }
        }
        lastLoggedCharLen = textView.textStorage.length
        KeyboardDiagnosticsLog.record("send", details: "len=\(finalLen) liveLen=\(liveLen) preserved=\(preservedLen)")
        syncObservedControls()
    }

    private func startVoiceInput() {
        let recognizer: (@Sendable ([Float]) async throws -> String)?
        if let bridge {
            recognizer = bridge.canDictate() ? bridge.dictate : nil
        } else {
            recognizer = directDictate
        }
        guard let recognizer else {
            voice.failure = ChatVoiceFailure.unavailable.localizedDescription
            syncVoiceFailureBanner()
            return
        }
        _ = flushComposerDraft(blur: true)
        if let bridge { bridge.onCompose() } else { directOnCompose() }
        let stopPlayback = bridge?.stopPlayback ?? directStopPlayback
        voice.start(recognize: recognizer, stopPlayback: stopPlayback) { [weak self] result in
            guard let self else { return }
            let current = self.store?.draft ?? self.fallbackExternalText
            let merged = current.isEmpty ? result : current + "\n" + result
            if let store = self.store {
                store.setDraft(merged)
                self.lastObservedExternalRevision = store.draftExternalRevision
            } else {
                self.fallbackExternalText = merged
                self.onFallbackCommitText?(merged)
            }
            self.applyExternalText(merged)
            self.controller?.focus(moveCaretToEnd: true)
        }
        syncObservedControls()
    }

    private func reportError(_ message: String) {
        if let bridge { bridge.onError(message) } else { directOnError?(message) }
    }

    private func previewAttachment(_ attachment: AgentAttachment) {
        if let bridge { bridge.onPreviewAttachment(attachment) } else { directOnPreviewAttachment?(attachment) }
    }

    /// Owning view controller in this view's own responder chain (never walks `.presentedViewController`),
    /// used strictly for UIKit child view-controller containment (`addChild` for `voiceHostController`).
    private func resolveOwningViewController() -> UIViewController? {
        if let provided = presentingViewController?() {
            return provided
        }
        var responder: UIResponder? = next
        while let current = responder {
            if let vc = current as? UIViewController {
                return vc
            }
            responder = current.next
        }
        return nil
    }

    /// Topmost presenter (walks `.presentedViewController`), used strictly for modal pickers & alerts.
    private func resolvePresentingViewController() -> UIViewController? {
        if let owner = resolveOwningViewController() {
            return topMostViewController(from: owner)
        }
        if let root = window?.rootViewController {
            return topMostViewController(from: root)
        }
        return nil
    }

    private func topMostViewController(from root: UIViewController) -> UIViewController {
        var current = root
        while let presented = current.presentedViewController, !presented.isBeingDismissed {
            current = presented
        }
        return current
    }

    private func openCamera() {
        let attachmentsCount = store?.draftAttachments.count ?? 0
        guard cameraRequest == nil, !isImportingAttachments, attachmentsCount < AgentAttachment.maxAttachmentCount else { return }
        _ = flushComposerDraft(blur: true)
        let requestID = UUID()
        cameraRequestID = requestID
        cameraRequest = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.cameraRequestID == requestID {
                    self.cameraRequestID = nil
                    self.cameraRequest = nil
                    self.syncObservedControls()
                }
            }
            self.syncObservedControls()
            let failure = await ChatCameraPicker.authorizationFailure()
            guard !Task.isCancelled, self.cameraRequestID == requestID else { return }
            if let failure {
                self.presentCameraFailureAlert(failure)
                return
            }
            guard let presenter = self.resolvePresentingViewController() else { return }
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.mediaTypes = [UTType.image.identifier]
            picker.cameraCaptureMode = .photo
            picker.allowsEditing = false
            picker.delegate = self
            picker.modalPresentationStyle = .fullScreen
            presenter.present(picker, animated: true)
        }
    }

    private func presentCameraFailureAlert(_ failure: ChatCameraFailure) {
        guard let presenter = resolvePresentingViewController() else { return }
        let alert = UIAlertController(
            title: String(localized: "无法使用相机"),
            message: failure.message,
            preferredStyle: .alert
        )
        if failure == .denied {
            alert.addAction(UIAlertAction(title: String(localized: "打开设置"), style: .default) { _ in
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            })
        }
        alert.addAction(UIAlertAction(title: String(localized: "取消"), style: .cancel))
        presenter.present(alert, animated: true)
    }

    private func openPhotoLibrary() {
        let attachmentsCount = store?.draftAttachments.count ?? 0
        guard !isImportingAttachments, attachmentsCount < AgentAttachment.maxAttachmentCount,
              let presenter = resolvePresentingViewController() else { return }
        _ = flushComposerDraft(blur: true)
        var configuration = PHPickerConfiguration()
        configuration.filter = .any(of: [.images, .videos])
        configuration.selectionLimit = max(1, AgentAttachment.maxAttachmentCount - attachmentsCount)
        // Deliver native HEIC/JPEG representation directly instead of blocking the Photos
        // extension process on synchronous HEIC -> JPEG transcoding before returning.
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        presenter.present(picker, animated: true)
    }

    private func openDocumentPicker() {
        let attachmentsCount = store?.draftAttachments.count ?? 0
        guard !isImportingAttachments, attachmentsCount < AgentAttachment.maxAttachmentCount,
              let presenter = resolvePresentingViewController() else { return }
        _ = flushComposerDraft(blur: true)
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: ClientAttachmentImporter.allowedTypes, asCopy: false)
        picker.allowsMultipleSelection = true
        picker.delegate = self
        presenter.present(picker, animated: true)
    }

    // MARK: - Picker Delegates

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
    }

    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true)
        guard let image = info[.originalImage] as? UIImage else {
            reportError(ChatAttachmentImportError.unreadable.localizedDescription)
            return
        }
        isImportingAttachments = true
        syncObservedControls()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isImportingAttachments = false
                self.syncObservedControls()
            }
            do {
                let value = try await Task.detached(priority: .userInitiated) {
                    try ChatAttachmentImporter.cameraImage(image)
                }.value
                try await self.store?.addAttachmentsAsync([value])
            } catch {
                self.reportError(error.localizedDescription)
            }
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard urls.count + (store?.draftAttachments.count ?? 0) <= AgentAttachment.maxAttachmentCount else {
            reportError(String(localized: "一次最多添加 9 个附件。"))
            return
        }
        isImportingAttachments = true
        syncObservedControls()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isImportingAttachments = false
                self.syncObservedControls()
            }
            do {
                let values = try await Task.detached(priority: .userInitiated) {
                    try urls.map(ClientAttachmentImporter.file)
                }.value
                try await self.store?.addAttachmentsAsync(values)
            } catch {
                self.reportError(error.localizedDescription)
            }
        }
    }

    private struct UncheckedSendableProvider: @unchecked Sendable {
        let provider: NSItemProvider
    }

    private func handlePhotoPickerProviders(_ providers: [NSItemProvider]) {
        guard !providers.isEmpty else { return }
        guard providers.count + (store?.draftAttachments.count ?? 0) <= AgentAttachment.maxAttachmentCount else {
            reportError(String(localized: "一次最多添加 9 个附件。"))
            return
        }
        isImportingAttachments = true
        syncObservedControls()
        let boxed = providers.map(UncheckedSendableProvider.init)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isImportingAttachments = false
                self.syncObservedControls()
            }
            do {
                // Load and downscale selected photos concurrently off MainActor while preserving
                // user selection order, avoiding serial iCloud/HEIC bottlenecks.
                let indexed = try await withThrowingTaskGroup(of: (Int, AgentAttachment).self) { group in
                    for (index, item) in boxed.enumerated() {
                        group.addTask(priority: .userInitiated) {
                            let attachment = try await Self.loadPhotoLibraryAttachment(from: item.provider)
                            return (index, attachment)
                        }
                    }
                    var results: [(Int, AgentAttachment)] = []
                    results.reserveCapacity(boxed.count)
                    for try await pair in group {
                        results.append(pair)
                    }
                    return results.sorted { $0.0 < $1.0 }.map(\.1)
                }
                try await self.store?.addAttachmentsAsync(indexed)
            } catch {
                self.reportError(error.localizedDescription)
            }
        }
    }

    private nonisolated static func loadPhotoLibraryAttachment(from provider: NSItemProvider) async throws -> AgentAttachment {
        // Keep Live Photos on the image path when an `.image` representation is also present.
        let hasImage = provider.registeredTypeIdentifiers.contains { UTType($0)?.conforms(to: .image) == true }
        if !hasImage, let movieTypeID = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .movie) == true }) {
            return try await loadVideoViaFileRepresentation(from: provider, typeID: movieTypeID)
        }
        return try await loadImageAttachment(from: provider)
    }

    private nonisolated static func loadVideoViaFileRepresentation(
        from provider: NSItemProvider,
        typeID: String
    ) async throws -> AgentAttachment {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: typeID) { url, error in
                guard let url else {
                    continuation.resume(throwing: error ?? ClientAttachmentImportError.unreadable)
                    return
                }
                do {
                    let utType = UTType(typeID)
                    let ext = url.pathExtension.lowercased().isEmpty
                        ? (utType?.preferredFilenameExtension ?? "mp4")
                        : url.pathExtension.lowercased()
                    let safeName = ClientAttachmentImporter.sanitizedAttachmentName(
                        provider.suggestedName ?? url.lastPathComponent,
                        fallbackStem: "video",
                        fallbackExtension: ext
                    )
                    let attachment = try ClientAttachmentImporter.video(at: url, name: safeName, ext: ext, type: utType)
                    continuation.resume(returning: attachment)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func loadImageAttachment(from provider: NSItemProvider) async throws -> AgentAttachment {
        let typeID = provider.registeredTypeIdentifiers.first {
            UTType($0)?.conforms(to: .image) == true
        } ?? UTType.image.identifier
        do {
            return try await loadImageViaFileRepresentation(from: provider, typeID: typeID)
        } catch {
            let data = try await loadImageData(from: provider, typeID: typeID)
            return try ClientAttachmentImporter.image(data)
        }
    }

    private nonisolated static func loadImageViaFileRepresentation(
        from provider: NSItemProvider,
        typeID: String
    ) async throws -> AgentAttachment {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: typeID) { url, error in
                guard let url else {
                    continuation.resume(throwing: error ?? ClientAttachmentImportError.unreadable)
                    return
                }
                // Read the original image bytes and generate a 320px thumbnail before returning from
                // the completion handler (Photos deletes the temporary file on return).
                do {
                    let attachment = try ClientAttachmentImporter.image(at: url, name: provider.suggestedName)
                    continuation.resume(returning: attachment)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func loadImageData(
        from provider: NSItemProvider,
        typeID: String
    ) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, error in
                if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error ?? ClientAttachmentImportError.unreadable)
                }
            }
        }
    }

    // MARK: - Pure UIKit Attachment Strip

    private func rebuildAttachmentStrip(attachments: [AgentAttachment]) {
        for subview in attachmentStack.arrangedSubviews {
            attachmentStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        guard !attachments.isEmpty else {
            if !attachmentScrollView.isHidden {
                attachmentScrollView.isHidden = true
                invalidateIntrinsicContentSize()
            }
            return
        }
        attachmentScrollView.isHidden = false
        let allRecording = attachments.allSatisfy { $0.recording != nil }
        attachmentScrollHeightConstraint.constant = allRecording ? 68 : 120
        for item in attachments {
            attachmentStack.addArrangedSubview(makeAttachmentChipView(for: item))
        }
        invalidateIntrinsicContentSize()
    }

    private func makeAttachmentChipView(for item: AgentAttachment) -> UIView {
        let ink = UIColor(named: "PhoneInk") ?? .label
        let muted = UIColor(named: "PhoneMuted") ?? .secondaryLabel
        let surface = UIColor(named: "PhoneSurface") ?? .secondarySystemBackground
        let chipBackground = UIAccessibility.isReduceTransparencyEnabled
            ? surface
            : ink.withAlphaComponent(0.08)
        let canvas = UIColor(named: "PhoneBackground") ?? .systemBackground

        let container = AttachmentChipContainerView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.backgroundColor = .clear
        container.accessibilityIdentifier = "assistant.attachment.\(item.id)"

        if item.recording != nil {
            let pill = UIView()
            pill.translatesAutoresizingMaskIntoConstraints = false
            pill.backgroundColor = chipBackground
            pill.layer.cornerRadius = 12
            pill.layer.cornerCurve = .continuous
            pill.accessibilityIdentifier = "assistant.recording-reference"

            let icon = UIImageView(image: UIImage(systemName: "waveform", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)))
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.tintColor = ink

            let label = UILabel()
            label.translatesAutoresizingMaskIntoConstraints = false
            label.text = item.name
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.textColor = ink

            pill.addSubview(icon)
            pill.addSubview(label)
            container.addSubview(pill)
            NSLayoutConstraint.activate([
                pill.topAnchor.constraint(equalTo: container.topAnchor),
                pill.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                pill.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                pill.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                pill.heightAnchor.constraint(equalToConstant: 44),
                icon.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 12),
                icon.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
                label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -20),
                label.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            ])
        } else {
            let previewButton = UIButton(type: .custom)
            previewButton.translatesAutoresizingMaskIntoConstraints = false
            previewButton.backgroundColor = chipBackground
            previewButton.layer.cornerRadius = 12
            previewButton.layer.cornerCurve = .continuous
            previewButton.clipsToBounds = true
            previewButton.layer.borderWidth = 0.5
            previewButton.layer.borderColor = muted.withAlphaComponent(0.2).resolvedColor(with: traitCollection).cgColor
            previewButton.accessibilityLabel = String(localized: "预览\(item.name)")
            previewButton.addAction(UIAction { [weak self] _ in
                self?.previewAttachment(item)
            }, for: .touchUpInside)

            if item.isVideoDocument {
                previewButton.backgroundColor = UIColor(red: 16/255, green: 17/255, blue: 22/255, alpha: 1)
                if let bytes = item.preview, let uiImage = UIImage(data: bytes) {
                    let imageView = UIImageView(image: uiImage)
                    imageView.translatesAutoresizingMaskIntoConstraints = false
                    imageView.contentMode = .scaleAspectFill
                    imageView.isUserInteractionEnabled = false
                    imageView.isAccessibilityElement = false
                    previewButton.addSubview(imageView)
                    NSLayoutConstraint.activate([
                        imageView.topAnchor.constraint(equalTo: previewButton.topAnchor),
                        imageView.bottomAnchor.constraint(equalTo: previewButton.bottomAnchor),
                        imageView.leadingAnchor.constraint(equalTo: previewButton.leadingAnchor),
                        imageView.trailingAnchor.constraint(equalTo: previewButton.trailingAnchor),
                    ])
                }
                ClientVideoThumbnailOverlay.install(
                    on: previewButton,
                    duration: item.displayDuration,
                    orbSize: 30,
                    iconPointSize: 11,
                    durationFontSize: 9.5,
                    durationInsets: UIEdgeInsets(top: 0, left: 0, bottom: 5, right: 6)
                )
            } else if let bytes = item.preview ?? item.data, let uiImage = UIImage(data: bytes) {
                let imageView = UIImageView(image: uiImage)
                imageView.translatesAutoresizingMaskIntoConstraints = false
                imageView.contentMode = .scaleAspectFit
                imageView.isUserInteractionEnabled = false
                imageView.isAccessibilityElement = false
                previewButton.addSubview(imageView)
                NSLayoutConstraint.activate([
                    imageView.topAnchor.constraint(equalTo: previewButton.topAnchor),
                    imageView.bottomAnchor.constraint(equalTo: previewButton.bottomAnchor),
                    imageView.leadingAnchor.constraint(equalTo: previewButton.leadingAnchor),
                    imageView.trailingAnchor.constraint(equalTo: previewButton.trailingAnchor),
                ])
            } else {
                let docStack = UIStackView()
                docStack.translatesAutoresizingMaskIntoConstraints = false
                docStack.axis = .vertical
                docStack.alignment = .leading
                docStack.spacing = 4
                docStack.isUserInteractionEnabled = false

                let nameLabel = UILabel()
                nameLabel.text = item.name
                nameLabel.font = .systemFont(ofSize: 12)
                nameLabel.textColor = ink
                nameLabel.numberOfLines = 2

                let sizeLabel = UILabel()
                sizeLabel.text = item.displaySize
                sizeLabel.font = .systemFont(ofSize: 11)
                sizeLabel.textColor = muted

                let spacer = UIView()
                spacer.setContentHuggingPriority(.defaultLow, for: .vertical)

                let badgeContainer = UIView()
                badgeContainer.backgroundColor = canvas
                badgeContainer.layer.cornerRadius = 5
                badgeContainer.layer.cornerCurve = .continuous
                let formatLabel = UILabel()
                formatLabel.translatesAutoresizingMaskIntoConstraints = false
                formatLabel.text = item.displayFormat
                formatLabel.font = .systemFont(ofSize: 10, weight: .medium)
                formatLabel.textColor = muted
                badgeContainer.addSubview(formatLabel)
                NSLayoutConstraint.activate([
                    formatLabel.topAnchor.constraint(equalTo: badgeContainer.topAnchor, constant: 2),
                    formatLabel.bottomAnchor.constraint(equalTo: badgeContainer.bottomAnchor, constant: -2),
                    formatLabel.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 6),
                    formatLabel.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -6),
                ])

                docStack.addArrangedSubview(nameLabel)
                docStack.addArrangedSubview(sizeLabel)
                docStack.addArrangedSubview(spacer)
                docStack.addArrangedSubview(badgeContainer)

                previewButton.addSubview(docStack)
                NSLayoutConstraint.activate([
                    docStack.topAnchor.constraint(equalTo: previewButton.topAnchor, constant: 10),
                    docStack.bottomAnchor.constraint(equalTo: previewButton.bottomAnchor, constant: -10),
                    docStack.leadingAnchor.constraint(equalTo: previewButton.leadingAnchor, constant: 10),
                    docStack.trailingAnchor.constraint(equalTo: previewButton.trailingAnchor, constant: -10),
                ])
            }

            container.addSubview(previewButton)
            NSLayoutConstraint.activate([
                previewButton.topAnchor.constraint(equalTo: container.topAnchor),
                previewButton.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                previewButton.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                previewButton.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                previewButton.widthAnchor.constraint(equalToConstant: 96),
                previewButton.heightAnchor.constraint(equalToConstant: 96),
            ])
        }

        let removeButton = UIButton(type: .system)
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        removeButton.accessibilityLabel = String(localized: "移除\(item.name)")
        removeButton.addAction(UIAction { [weak self] _ in
            self?.store?.removeAttachment(item.id)
        }, for: .touchUpInside)

        let badgeCircle = UIView()
        badgeCircle.translatesAutoresizingMaskIntoConstraints = false
        badgeCircle.isUserInteractionEnabled = false
        badgeCircle.backgroundColor = canvas
        badgeCircle.layer.cornerRadius = 10
        badgeCircle.layer.borderWidth = 0.5
        badgeCircle.layer.borderColor = muted.withAlphaComponent(0.25).resolvedColor(with: traitCollection).cgColor

        let xIcon = UIImageView(image: UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)))
        xIcon.translatesAutoresizingMaskIntoConstraints = false
        xIcon.tintColor = ink
        xIcon.isUserInteractionEnabled = false
        badgeCircle.addSubview(xIcon)
        removeButton.addSubview(badgeCircle)
        container.addSubview(removeButton)
        container.removeButton = removeButton

        NSLayoutConstraint.activate([
            removeButton.widthAnchor.constraint(equalToConstant: 36),
            removeButton.heightAnchor.constraint(equalToConstant: 36),
            removeButton.centerXAnchor.constraint(equalTo: container.trailingAnchor, constant: -4),
            removeButton.centerYAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            badgeCircle.centerXAnchor.constraint(equalTo: removeButton.centerXAnchor),
            badgeCircle.centerYAnchor.constraint(equalTo: removeButton.centerYAnchor),
            badgeCircle.widthAnchor.constraint(equalToConstant: 20),
            badgeCircle.heightAnchor.constraint(equalToConstant: 20),
            xIcon.centerXAnchor.constraint(equalTo: badgeCircle.centerXAnchor),
            xIcon.centerYAnchor.constraint(equalTo: badgeCircle.centerYAnchor),
        ])

        return container
    }
}

extension NativeChatComposerBarView: PHPickerViewControllerDelegate {
    nonisolated func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        nonisolated(unsafe) let providers = results.map(\.itemProvider)
        MainActor.assumeIsolated {
            picker.dismiss(animated: true)
            handlePhotoPickerProviders(providers)
        }
    }
}

/// Routes overhanging corner-button touches strictly to `removeButton` without expanding
/// `point(inside:)` symmetrically (so adjacent chips never swallow a neighbor's `×` tap).
private final class AttachmentChipContainerView: UIView {
    weak var removeButton: UIButton?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01, isUserInteractionEnabled else { return nil }
        if let removeButton, !removeButton.isHidden, removeButton.alpha > 0.01, removeButton.isUserInteractionEnabled {
            let converted = convert(point, to: removeButton)
            if removeButton.point(inside: converted, with: event) {
                return removeButton.hitTest(converted, with: event) ?? removeButton
            }
        }
        return super.hitTest(point, with: event)
    }
}

/// Thin 1-layer SwiftUI bridge for standalone `ClientComposer` usage in tests/previews on iOS.
/// Production Chat embeds `NativeChatComposerBarView` directly in `ChatKeyboardDockedViewController`
/// without any `UIHostingController` or `UIViewRepresentable` wrapper around the composer.
struct NativeChatComposerBarRepresentable: UIViewRepresentable {
    @Binding var text: String
    let store: RemoteTaskStore?
    let controller: NativeComposerController
    let editingState: ComposerEditingState?
    let bridge: ComposerHostBridge?
    let earphone: EarphoneCaptureRuntime?
    let prompt: String
    let inputID: String
    let sendID: String
    let focusRequestToken: UInt64
    let voiceInputEnabled: Bool
    let dictate: (@Sendable ([Float]) async throws -> String)?
    let stopPlayback: () async -> Void
    let onCompose: () -> Void
    let onPreviewAttachment: ((AgentAttachment) -> Void)?
    let onError: ((String) -> Void)?
    let send: () -> Void

    func makeUIView(context: Context) -> NativeChatComposerBarView {
        let binding = _text
        let bar = NativeChatComposerBarView(
            store: store,
            controller: controller,
            editingState: editingState,
            bridge: bridge,
            earphone: earphone,
            prompt: prompt,
            inputID: inputID,
            sendID: sendID,
            initialFallbackText: store == nil ? binding.wrappedValue : "",
            readFallbackText: store == nil ? { binding.wrappedValue } : nil,
            onFallbackCommitText: store == nil ? { updated in
                if binding.wrappedValue != updated { binding.wrappedValue = updated }
            } : nil,
            onSend: send
        )
        bar.setContentHuggingPriority(.required, for: .vertical)
        bar.setContentCompressionResistancePriority(.required, for: .vertical)
        return bar
    }

    func updateUIView(_ bar: NativeChatComposerBarView, context: Context) {
        let binding = _text
        bar.updateConfiguration(
            store: store,
            controller: controller,
            editingState: editingState,
            bridge: bridge,
            earphone: earphone,
            prompt: prompt,
            inputID: inputID,
            sendID: sendID,
            directFocusToken: focusRequestToken,
            directVoiceInputEnabled: voiceInputEnabled,
            directDictate: dictate,
            directStopPlayback: stopPlayback,
            directOnCompose: onCompose,
            directOnPreviewAttachment: onPreviewAttachment,
            directOnError: onError,
            fallbackText: store == nil ? binding.wrappedValue : nil,
            readFallbackText: store == nil ? { binding.wrappedValue } : nil,
            onFallbackCommitText: store == nil ? { updated in
                if binding.wrappedValue != updated { binding.wrappedValue = updated }
            } : nil,
            onSend: send
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: NativeChatComposerBarView, context: Context) -> CGSize? {
        let width: CGFloat
        if let proposedWidth = proposal.width, proposedWidth.isFinite {
            width = max(0, proposedWidth)
        } else {
            width = uiView.bounds.width > 1 ? uiView.bounds.width : 320
        }
        uiView.prepareHeightForContainerWidth(width)
        let target = CGSize(width: width, height: UIView.layoutFittingCompressedSize.height)
        let measured = uiView.systemLayoutSizeFitting(
            target,
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        return CGSize(width: width, height: max(52, ceil(measured.height)))
    }
}
#endif

extension View {
    @ViewBuilder func composerSurface() -> some View {
        momoElevatedCard(cornerRadius: 24, shadowStrength: 0.85)
    }
}

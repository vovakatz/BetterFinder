import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PDFKit
import QuickLookUI
import ImageIO

private enum PreviewContent: @unchecked Sendable {
    case none
    /// The text itself is in `editedFile`.
    case text
    case image(NSImage)
    case pdf(PDFDocument)
    /// Anything else that macOS can show. The date tells when the file changes.
    case quickLook(URL, Date?)
    case unsupported(String)
}

struct PreviewWidgetView: View {
    let selectedURLs: Set<URL>
    @Binding var widgetType: WidgetType
    @State private var content: PreviewContent = .none
    @State private var editedFile: EditedFile?
    @State private var window = WindowReference()
    @State private var isAskingAboutDisk = false
    @State private var textLanguage: SyntaxLanguage?
    @State private var fileModDate: Date?
    @State private var pollTask: Task<Void, Never>?
    @State private var loadTask: Task<Void, Never>?
    @State private var viewSize: CGSize = .zero
    @State private var loadedMaxDimension: CGFloat = 0
    @State private var currentImageURL: URL?
    @State private var zoomScale: CGFloat = 1.0
    @State private var steadyZoomScale: CGFloat = 1.0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            previewHeader
                .fixedSize(horizontal: false, vertical: true)

            Group {
                if selectedURLs.count == 0 {
                    Text("No Selection")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 20)
                } else if selectedURLs.count > 1 {
                    Text("\(selectedURLs.count.itemCount) selected")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 20)
                } else {
                    switch content {
                    case .none:
                        Color.clear
                    case .text:
                        if let editedFile {
                            @Bindable var file = editedFile
                            // A new view for each file, so Undo can't bring back
                            // text from the previous one.
                            SyntaxHighlightingTextView(text: $file.text, language: textLanguage)
                                .id(ObjectIdentifier(file))
                        }
                    case .image(let nsImage):
                        ZoomableImageView(
                            nsImage: nsImage,
                            zoomScale: $zoomScale,
                            steadyZoomScale: $steadyZoomScale
                        )
                    case .pdf(let document):
                        PDFKitView(document: document)
                    case .quickLook(let file, let date):
                        QuickLookView(file: file, date: date)
                    case .unsupported(let kind):
                        Text("Preview not available for \(kind)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 20)
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { newSize in
                let neededMax = max(newSize.width, newSize.height) * 2.0 * zoomScale
                if neededMax > loadedMaxDimension, currentImageURL != nil {
                    viewSize = newSize
                    reloadImageForSize()
                } else {
                    viewSize = newSize
                }
            }
            .onChange(of: zoomScale) { _, newZoom in
                let neededMax = max(viewSize.width, viewSize.height) * 2.0 * newZoom
                if neededMax > loadedMaxDimension, currentImageURL != nil {
                    reloadImageForSize()
                }
            }
        }
        .frame(maxHeight: .infinity)
        .background(WindowReader { newWindow in
            // Kept when the panel closes, to ask about unsaved edits there.
            if let newWindow { window.value = newWindow }
        })
        .onAppear { loadPreviewAsync(); startPolling() }
        .onDisappear {
            pollTask?.cancel()
            loadTask?.cancel()
            leaveEditedFile()
        }
        .onChange(of: selectedURLs) { _, newURLs in
            if let editedFile, editedFile.hasChanges, newURLs != [editedFile.url] { leaveEditedFile() }
            loadPreviewAsync()
            startPolling()
        }
        .onChange(of: fileModDate) { _, _ in loadPreviewAsync() }
        .onReceive(NotificationCenter.default.publisher(for: MenuCommand.notification)) { notification in
            guard case .save? = notification.object as? MenuCommand, window.value?.isKeyWindow == true,
                  let editedFile, editedFile.hasChanges else { return }
            save(editedFile)
        }
    }

    private final class WindowReference {
        weak var value: NSWindow?
    }

    private var previewHeader: some View {
        WidgetHeaderView(widgetType: $widgetType) {
            if let editedFile {
                let hasChanges = editedFile.hasChanges
                Button {
                    save(editedFile)
                } label: {
                    Text("Save")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(hasChanges ? Color.accentColor : Color.gray.opacity(0.3))
                        .foregroundStyle(hasChanges ? .white : .secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .disabled(!hasChanges)
            }
        }
    }

    private func save(_ file: EditedFile) {
        Task {
            if file.isChangedOnDisk, await !resolveChangeOnDisk(of: file) { return }
            do {
                _ = try await EditPrompt.save(file, in: window.value)
            } catch {
                ConflictPrompt.showErrors(
                    [error.localizedDescription],
                    title: "“\(file.name)” couldn’t be saved.",
                    in: window.value
                )
            }
        }
    }

    /// Returns false if the user chose the version on disk.
    private func resolveChangeOnDisk(of file: EditedFile) async -> Bool {
        isAskingAboutDisk = true
        defer { isAskingAboutDisk = false }
        if await EditPrompt.keepEdits(to: file, in: window.value) {
            file.acceptChangeOnDisk()
            return true
        }
        if editedFile === file {
            editedFile = nil
            content = .none
            loadPreviewAsync()
        }
        return false
    }

    /// Takes the file out of the editor. If it has unsaved edits, it lives on
    /// until the user has decided about them.
    private func leaveEditedFile() {
        guard let file = editedFile else { return }
        editedFile = nil
        content = .none
        guard file.hasChanges else { return }
        let window = window.value
        Task { await EditPrompt.saveBeforeLeaving(file, in: window) }
    }

    private func loadPreviewAsync() {
        loadTask?.cancel()

        guard selectedURLs.count == 1, let url = selectedURLs.first else {
            leaveEditedFile()
            content = .none
            textLanguage = nil
            currentImageURL = nil
            loadedMaxDimension = 0
            zoomScale = 1.0
            steadyZoomScale = 1.0
            return
        }

        if url != currentImageURL {
            zoomScale = 1.0
            steadyZoomScale = 1.0
        }

        // Use 800 default when view hasn't laid out yet, covers most widget sizes at 2x
        let maxDimension = viewSize == .zero ? 800.0 : max(viewSize.width, viewSize.height) * 2.0
        loadTask = Task {
            let result = await loadPreviewContent(url: url, maxDimension: maxDimension)
            guard !Task.isCancelled else { return }
            if let editedFile, editedFile.hasChanges {
                // Typed while this loaded. For the same file, polling will
                // notice that it changed on disk, and ask.
                if editedFile.url == url { return }
                leaveEditedFile()
            }
            content = result.content
            editedFile = result.text.map { EditedFile(url: url, text: $0, date: result.date, format: result.format) }
            if let editedFile { EditPrompt.track(editedFile, in: window.value) }
            textLanguage = result.textLanguage
            currentImageURL = result.isImage ? url : nil
            loadedMaxDimension = result.isImage ? result.loadedDimension : 0
        }
    }

    private func reloadImageForSize() {
        loadTask?.cancel()
        guard let url = currentImageURL else { return }
        let maxDimension = max(viewSize.width, viewSize.height) * 2.0 * zoomScale

        loadTask = Task {
            let result = await Self.loadDownsampledImage(url: url, maxDimension: maxDimension)
            guard !Task.isCancelled else { return }
            content = result.content
            loadedMaxDimension = result.loadedDimension
        }
    }

    private struct PreviewResult: Sendable {
        let content: PreviewContent
        let text: String?
        let format: TextFormat
        let date: Date?
        let textLanguage: SyntaxLanguage?
        let isImage: Bool
        let loadedDimension: CGFloat

        nonisolated init(content: PreviewContent, text: String? = nil, format: TextFormat = .utf8, date: Date? = nil, textLanguage: SyntaxLanguage? = nil, isImage: Bool = false, loadedDimension: CGFloat = 0) {
            self.content = content
            self.text = text
            self.format = format
            self.date = date
            self.textLanguage = textLanguage
            self.isImage = isImage
            self.loadedDimension = loadedDimension
        }
    }

    private static func loadDownsampledImage(url: URL, maxDimension: CGFloat) async -> PreviewResult {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                return PreviewResult(content: .unsupported("Image"), isImage: true)
            }

            // Get original image dimensions to avoid upsampling
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let pixelWidth = properties?[kCGImagePropertyPixelWidth] as? CGFloat ?? 0
            let pixelHeight = properties?[kCGImagePropertyPixelHeight] as? CGFloat ?? 0
            let originalMax = max(pixelWidth, pixelHeight)

            let requestedSize = max(maxDimension, 100)
            let isFullResolution = originalMax > 0 && requestedSize >= originalMax
            let thumbnailSize = isFullResolution ? originalMax : requestedSize

            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: thumbnailSize,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
            ]

            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return PreviewResult(content: .unsupported("Image"), isImage: true)
            }

            let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            // If at full resolution, report infinity so we never try to reload larger
            let reportedDimension: CGFloat = isFullResolution ? .greatestFiniteMagnitude : requestedSize
            return PreviewResult(content: .image(nsImage), isImage: true, loadedDimension: reportedDimension)
        }.value
    }

    private func loadPreviewContent(url: URL, maxDimension: CGFloat) async -> PreviewResult {
        await Task.detached(priority: .userInitiated) {
            guard let resourceValues = try? url.resourceValues(forKeys: [.contentTypeKey]),
                  let utType = resourceValues.contentType else {
                return PreviewResult(content: .unsupported("Unknown"))
            }

            if utType.conforms(to: .directory), !url.isPackage {
                return PreviewResult(content: .unsupported(utType.localizedDescription ?? utType.identifier))
            }

            if Self.isSVG(url: url, utType: utType) {
                // Not in a web view, which would run the file's scripts and
                // load what it links to.
                if let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 {
                    // Sharp at any size, so there's never a larger one to load.
                    return PreviewResult(content: .image(image), isImage: true, loadedDimension: .greatestFiniteMagnitude)
                }
            } else if utType.conforms(to: .pdf) {
                if let document = PDFDocument(url: url) { return PreviewResult(content: .pdf(document)) }
            } else if utType.conforms(to: .image) {
                let result = await Self.loadDownsampledImage(url: url, maxDimension: maxDimension)
                if case .image = result.content { return result }
            } else if let result = Self.loadTextResult(from: url, utType: utType) {
                return result
            }
            return PreviewResult(content: .quickLook(url, EditedFile.modificationDate(of: url)))
        }.value
    }

    nonisolated private static func isSVG(url: URL, utType: UTType) -> Bool {
        if utType.identifier == "public.svg-image" {
            return true
        }

        if utType.preferredFilenameExtension?.caseInsensitiveCompare("svg") == .orderedSame {
            return true
        }

        return url.pathExtension.caseInsensitiveCompare("svg") == .orderedSame
    }

    /// Nil if it isn't a text file.
    nonisolated private static func loadTextResult(from url: URL, utType: UTType) -> PreviewResult? {
        let isText = [UTType.text, .sourceCode, .json, .xml, .yaml, .propertyList].contains { utType.conforms(to: $0) }
        let isUnknown = utType.isDynamic || utType == .data || utType == .unixExecutable
        guard !url.isPackage, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }

        let fileSize = attributes[.size] as? Int64 ?? 0
        if fileSize > 1_000_000 {
            return isText ? PreviewResult(content: .unsupported("File too large to edit (\(fileSize.formattedFileSize))")) : nil
        }
        let date = EditedFile.modificationDate(of: url)
        guard let (text, format) = try? TextFormat.read(url, as: isText ? .text : isUnknown ? .unknown : .other) else { return nil }
        return PreviewResult(content: .text, text: text, format: format, date: date, textLanguage: SyntaxLanguage.detect(url: url, utType: utType))
    }

    private func startPolling() {
        pollTask?.cancel()
        guard selectedURLs.count == 1, let url = selectedURLs.first, url.isFileURL else {
            pollTask = nil
            return
        }
        fileModDate = EditedFile.modificationDate(of: url)
        pollTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                let newDate = EditedFile.modificationDate(of: url)
                if let file = editedFile, file.url == url {
                    if file.hasChanges {
                        if file.isChangedOnDisk, !isAskingAboutDisk { _ = await resolveChangeOnDisk(of: file) }
                        continue
                    }
                    // Reloading after our own save would lose the cursor's place.
                    if newDate != nil, !file.isChangedOnDisk { continue }
                }
                if newDate != fileModDate {
                    fileModDate = newDate
                }
            }
        }
    }
}

private struct QuickLookView: NSViewRepresentable {
    let file: URL
    let date: Date?

    final class Coordinator {
        var date: Date?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.autostarts = false
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        let item = QuickLookItem(file)
        if view.previewItem?.previewItemURL != item.previewItemURL {
            view.previewItem = item
        } else if context.coordinator.date != date {
            view.refreshPreviewItem()
        }
        context.coordinator.date = date
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: Coordinator) {
        // Otherwise a movie could go on playing.
        view.close()
    }
}

private struct ZoomableImageView: NSViewRepresentable {
    let nsImage: NSImage
    @Binding var zoomScale: CGFloat
    @Binding var steadyZoomScale: CGFloat

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 1.0
        scrollView.maxMagnification = 10.0
        scrollView.backgroundColor = .clear
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.usesPredominantAxisScrolling = false

        let imageView = ImageDocumentView(image: nsImage)
        imageView.autoresizingMask = [.width, .height]
        imageView.frame = CGRect(origin: .zero, size: scrollView.contentSize)
        scrollView.documentView = imageView

        context.coordinator.scrollView = scrollView

        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.magnificationDidEnd(_:)),
            name: NSScrollView.didEndLiveMagnifyNotification,
            object: scrollView
        )

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let imageView = scrollView.documentView as? ImageDocumentView else { return }

        if imageView.image !== nsImage {
            imageView.image = nsImage
            imageView.needsDisplay = true
        }

        // Reset magnification only on file change (zoomScale reset to 1.0 by parent)
        if zoomScale == 1.0 && scrollView.magnification != 1.0 {
            scrollView.magnification = 1.0
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    class Coordinator {
        var parent: ZoomableImageView
        weak var scrollView: NSScrollView?

        init(parent: ZoomableImageView) {
            self.parent = parent
        }

        @objc func magnificationDidEnd(_ notification: Notification) {
            guard let scrollView else { return }
            parent.zoomScale = scrollView.magnification
            parent.steadyZoomScale = scrollView.magnification
        }
    }
}

private class ImageDocumentView: NSView {
    var image: NSImage

    init(image: NSImage) {
        self.image = image
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let imageSize = image.size
        guard imageSize.width > 0, imageSize.height > 0 else { return }

        let viewSize = bounds.size
        let scale = min(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        let scaledSize = NSSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let origin = NSPoint(
            x: (viewSize.width - scaledSize.width) / 2,
            y: (viewSize.height - scaledSize.height) / 2
        )

        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(origin: origin, size: scaledSize))
    }
}

private struct PDFKitView: NSViewRepresentable {
    let document: PDFDocument

    func makeNSView(context: Context) -> PDFView {
        let pdfView = PDFView()
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.document = document
        return pdfView
    }

    func updateNSView(_ pdfView: PDFView, context: Context) {
        if pdfView.document !== document {
            pdfView.document = document
        }
    }
}

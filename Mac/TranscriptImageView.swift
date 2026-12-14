import AppKit
import MFlowCore
import Observation
import UniformTypeIdentifiers

/// A single inline image. The row measures from metadata, but only entering the
/// viewport starts a transfer or holds on to the thumbnail's cache lease.
@MainActor
final class TranscriptImageView: NSView, NSDraggingSource {
    private let preview = NSImageView()
    private let source = AttachmentSourceView()
    private var file: MMFile?
    private weak var store: AttachmentStore?
    private weak var state: AttachmentWindowState?
    private var owner: UUID?
    private var files: () -> [MMFile] = { [] }
    private var sizeChanged: () -> Void = {}
    private var observation: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var rendering: Task<Void, Never>?
    private var lease: AttachmentOriginalLease?
    private var progressTask: Task<Void, Never>?
    private var progress: NSProgressIndicator?
    private var inViewport = false
    private var pixelWidth = 0
    private var aspect = 0.0
    private var hovered = false
    private var dragStart: NSPoint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.masksToBounds = true
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.setAccessibilityElement(false)
        addSubview(preview)
        addSubview(source)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
        toolTip = "Space to Quick Look · Double-click to open"
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityHelp(toolTip)
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Quick Look", target: self,
                                                                  selector: #selector(showQuickLook))])
    }

    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    deinit {
        observation?.cancel()
        loading?.cancel()
        rendering?.cancel()
        progressTask?.cancel()
    }

    private static func aspect(of file: MMFile, store: AttachmentStore) -> Double {
        store.info(for: file)?.aspect ?? file.imageAspectRatio ?? 4.0 / 3
    }

    static func size(file: MMFile, store: AttachmentStore, availableWidth: CGFloat) -> CGSize {
        let ratio = aspect(of: file, store: store)
        let width = min(max(1, availableWidth), 500, 500 * ratio)
        return CGSize(width: width, height: width / ratio)
    }

    func bind(file: MMFile, store: AttachmentStore, state: AttachmentWindowState?, owner: UUID?,
              files: @escaping () -> [MMFile], sizeChanged: @escaping () -> Void) {
        if self.file != file || self.store !== store || self.state !== state {
            reset()
            self.file = file
            self.store = store
            self.state = state
            source.fileID = file.id
            state?.previewSources.add(source)
            setAccessibilityLabel(file.name)
            aspect = Self.aspect(of: file, store: store)
            updateAppearance()
            // Observe just this file and window. Cancellation removes the
            // subscription even if the recycled row never sees another change.
            let changes = Observations {
                (Self.aspect(of: file, store: store), state?.selectedID == file.id,
                 state?.pendingPreviewID == file.id, store.thumbnailURL(for: file))
            }
            observation = Task { [weak self] in
                for await (ratio, selected, pending, url) in changes {
                    guard !Task.isCancelled, let self else { return }
                    self.updateAppearance()
                    if !selected, self.window?.firstResponder === self { self.window?.makeFirstResponder(nil) }
                    self.showProgress(pending && self.inViewport)
                    // Revocation and account changes can invalidate a displayed file.
                    if self.lease?.url != url, self.loading == nil {
                        self.clearPreview()
                        if url != nil { self.loadIfNeeded() }
                    }
                    if ratio != self.aspect {
                        self.aspect = ratio
                        self.sizeChanged()
                    }
                }
            }
        }
        self.owner = owner
        self.files = files
        self.sizeChanged = sizeChanged
    }

    func reset() {
        setVisible(false)
        setHovered(false)
        observation?.cancel()
        observation = nil
        state?.previewSources.remove(source)
        source.fileID = ""
        if window?.firstResponder === self { window?.makeFirstResponder(nil) }
        dragStart = nil
        file = nil
        store = nil
        state = nil
        owner = nil
        files = { [] }
        sizeChanged = {}
        setAccessibilityLabel(nil)
    }

    override func layout() {
        super.layout()
        preview.frame = bounds
        source.frame = bounds
        progress?.setFrameOrigin(NSPoint(x: bounds.midX - 15, y: bounds.midY - 15))
        loadIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        loadIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { setVisible(false) }
        else { loadIfNeeded() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        let selected = file != nil && state?.selectedID == file?.id
        layer?.borderColor = (selected ? NSColor.controlAccentColor : NSColor.separatorColor).cgColor
        layer?.borderWidth = selected ? 1.6 : 0.7
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        setAccessibilitySelected(selected)
    }

    func setVisible(_ visible: Bool) {
        guard inViewport != visible else { return }
        inViewport = visible
        if visible {
            loadIfNeeded()
            if let file { showProgress(state?.pendingPreviewID == file.id) }
        } else {
            clearPreview()
            showProgress(false)
            setHovered(false)
        }
    }

    private func clearPreview() {
        loading?.cancel()
        loading = nil
        rendering?.cancel()
        rendering = nil
        lease = nil
        pixelWidth = 0
        preview.image = nil
    }

    private func display(_ image: CGImage?) {
        preview.imageScaling = image == nil ? .scaleProportionallyDown : .scaleProportionallyUpOrDown
        preview.image = image.map { NSImage(cgImage: $0, size: .zero) }
            ?? NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
    }

    private func loadIfNeeded() {
        guard inViewport, let file, let store, let window, bounds.width > 0 else { return }
        // Follow AttachmentRenderer's width buckets during live resize.
        let width = Int(ceil(bounds.width * window.backingScaleFactor / 16)) * 16
        guard pixelWidth != width else { return }
        pixelWidth = width
        let renderer = AttachmentRenderer.shared
        let cachedURL = lease?.url ?? store.thumbnailURL(for: file)
        let hit = cachedURL.flatMap { renderer.cachedImage($0, pixelWidth: width) }
        if hit != nil || preview.image == nil { display(hit) }
        rendering?.cancel()
        if let lease {
            if hit == nil { render(lease) }
            return
        }

        // Even on a memory hit we need a checked lease until the row scrolls
        // away. Resizing must not restart a pending download.
        guard loading == nil else { return }
        loading = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let acquired = await store.acquireVisibleThumbnail(file, allowOriginal: true, preferPreview: true)
            guard !Task.isCancelled, let self else { return }
            self.loading = nil
            guard let lease = acquired else { self.display(nil); return }
            self.lease = lease
            if hit == nil || cachedURL != lease.url || self.pixelWidth != width { self.render(lease) }
        }
    }

    private func render(_ lease: AttachmentOriginalLease) {
        rendering = Task { [weak self, pixelWidth] in
            guard !Task.isCancelled else { return }
            let image = await AttachmentRenderer.shared.image(lease.url, pdf: false, pixelWidth: pixelWidth)
            if !Task.isCancelled { self?.display(image) }
        }
    }

    private func showProgress(_ show: Bool) {
        guard show else {
            progressTask?.cancel()
            progressTask = nil
            progress?.stopAnimation(nil)
            progress?.removeFromSuperview()
            progress = nil
            return
        }
        guard progressTask == nil else { return }
        progressTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self else { return }
            let indicator = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
            indicator.style = .spinning
            indicator.controlSize = .small
            indicator.wantsLayer = true
            indicator.layer?.cornerRadius = 15
            indicator.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            indicator.setAccessibilityLabel("Loading preview")
            self.addSubview(indicator)
            self.progress = indicator
            self.needsLayout = true
            indicator.startAnimation(nil)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseEntered(with event: NSEvent) { updateHover(event) }
    override func mouseMoved(with event: NSEvent) { updateHover(event) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    private func updateHover(_ event: NSEvent) {
        // The tracking area includes the part drawn beneath the composer.
        guard inViewport, let scroll = enclosingScrollView else { setHovered(inViewport); return }
        let point = scroll.contentView.convert(event.locationInWindow, from: nil)
        setHovered(scroll.exposedTranscriptBounds.contains(point))
    }

    private func setHovered(_ inside: Bool) {
        guard hovered != inside, let file else { return }
        hovered = inside
        state?.hover(file, among: inside ? files() : [], inside: inside)
    }

    override var acceptsFirstResponder: Bool { file != nil }

    override func becomeFirstResponder() -> Bool {
        guard let file, super.becomeFirstResponder() else { return false }
        state?.select(file, among: files(), owner: owner)
        return true
    }

    override func mouseDown(with event: NSEvent) { dragStart = event.locationInWindow }

    override func mouseUp(with event: NSEvent) {
        defer { dragStart = nil }
        guard dragStart != nil, let file, let store, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        if event.clickCount == 2 { store.open(file) }
        else if event.modifierFlags.contains(.option) { store.pin(file) }
        else if state?.selectionAtMouseDown == file.id { deselect() }
        else if window?.firstResponder === self || window?.makeFirstResponder(self) != true {
            state?.select(file, among: files(), owner: owner)
        }
    }

    private func deselect() {
        state?.deselect()
        if window?.firstResponder === self { window?.makeFirstResponder(nil) }
    }

    override func keyDown(with event: NSEvent) {
        if let file, state?.selectedID == file.id, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            if event.keyCode == 53 { deselect(); return }
            if event.keyCode == 49 {
                if !event.isARepeat { _ = showQuickLook() }
                return
            }
        }
        super.keyDown(with: event)
    }

    @objc private func showQuickLook() -> Bool {
        guard let store, let file else { return false }
        store.quickLook(file, among: files(), in: state)
        return true
    }

    override func accessibilityPerformPress() -> Bool { showQuickLook() }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let file, let store else { return nil }
        let menu = NSMenu()
        func add(_ title: String, _ action: @escaping () -> Void) {
            let item = menu.addItem(withTitle: title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = action
        }
        add("Save As…") { store.saveAs(file) }
        add("Quick Look") { [state, files] in store.quickLook(file, among: files(), in: state) }
        add("Open in Default App") { store.open(file) }
        add("Copy as PNG") { store.copyPNG(file) }
        add("Pin Image") { store.pin(file) }
        if let local = store.localFiles[file.id] {
            add("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([local]) }
        }
        return menu
    }

    @objc private func performMenuAction(_ sender: NSMenuItem) {
        (sender.representedObject as? () -> Void)?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart, let file, let store else { return }
        let point = event.locationInWindow
        guard hypot(point.x - dragStart.x, point.y - dragStart.y) > 3 else { return }
        self.dragStart = nil
        let promise = TranscriptImagePromise(file: file, store: store)
        let type = UTType(filenameExtension: file.fileExtension) ?? .image
        let provider = NSFilePromiseProvider(fileType: type.conforms(to: .image) ? type.identifier : UTType.image.identifier,
                                             delegate: promise)
        provider.userInfo = promise // The provider's delegate is weak and the row can be reused mid-drag.
        let item = NSDraggingItem(pasteboardWriter: provider)
        item.setDraggingFrame(bounds, contents: preview.image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}

private final class TranscriptImagePromise: NSObject, NSFilePromiseProviderDelegate, Sendable {
    let file: MMFile
    let store: AttachmentStore

    init(file: MMFile, store: AttachmentStore) {
        self.file = file
        self.store = store
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (file.name as NSString).lastPathComponent
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        // AppKit supplies a single-use callback without a Sendable annotation.
        struct Completion: @unchecked Sendable { let call: (Error?) -> Void }
        let completion = Completion(call: completionHandler)
        Task { @MainActor in
            do { try await store.export(file, to: url); completion.call(nil) }
            catch { completion.call(error) }
        }
    }
}

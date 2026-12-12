import AppKit
import MFlowCore
import Quartz
import SwiftUI

extension EnvironmentValues {
    @Entry var attachmentWindow: AttachmentWindowState? = nil
    @Entry var attachmentSpaceOwner: UUID? = nil
}

struct PinnedPlot: View {
    let image: CGImage
    let name: String
    let showOriginal: @MainActor () async throws -> Void
    @State private var opening = false
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 0) {
            Image(image, scale: 1, label: Text(verbatim: name))
                .resizable().scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if let failure {
                    Text(verbatim: failure).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Show Original Message") {
                    opening = true
                    failure = nil
                    Task {
                        defer { opening = false }
                        do { try await showOriginal() }
                        catch { failure = error.localizedDescription }
                    }
                }.disabled(opening)
            }.padding(.horizontal, 10).padding(.vertical, 6)
        }
    }
}

private struct AttachmentPresentation: ViewModifier {
    let store: AttachmentStore
    @State private var state = AttachmentWindowState()
    func body(content: Content) -> some View {
        content.environment(\.attachmentWindow, state)
            .background { AttachmentPanelHost(store: store, state: state).frame(width: 0, height: 0) }
            .alert("Attachment", isPresented: Binding(get: { store.message != nil }, set: { if !$0 { store.message = nil } })) {
                Button("OK") { store.message = nil }
            } message: { Text(store.message ?? "") }
    }
}

private struct ResetAttachmentFocus<Value: Equatable>: ViewModifier {
    let value: Value
    @Environment(\.attachmentWindow) private var state
    func body(content: Content) -> some View { content.onChange(of: value) { state?.resetFocus() } }
}

extension View {
    func attachmentPreview(_ store: AttachmentStore) -> some View { modifier(AttachmentPresentation(store: store)) }

    func resetAttachmentFocus<Value: Equatable>(onChangeOf value: Value) -> some View {
        modifier(ResetAttachmentFocus(value: value))
    }

    func attachmentPreviewSource(_ file: MMFile, preferred: Bool = false) -> some View {
        background { AttachmentPreviewSource(fileID: file.id, preferred: preferred).allowsHitTesting(false) }
    }

    func attachmentDropTarget(store: AttachmentStore, key: String) -> some View {
        onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for provider in providers {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { @Sendable data, _ in
                    guard let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else { return }
                    Task { @MainActor in store.stage([url], for: key) }
                }
            }
            return !providers.isEmpty
        }
    }
}

private struct AttachmentPreviewSource: NSViewRepresentable {
    let fileID: String
    let preferred: Bool
    @Environment(\.attachmentWindow) private var state

    func makeNSView(context: Context) -> AttachmentSourceView { AttachmentSourceView() }

    func updateNSView(_ view: AttachmentSourceView, context: Context) {
        view.fileID = fileID
        view.preferred = preferred
        state?.previewSources.add(view)
    }
}

final class AttachmentSourceView: NSView {
    var fileID = ""
    var preferred = false
    var visibleSourceRect: NSRect { bounds.intersection(visibleRect) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct AttachmentPanelHost: NSViewRepresentable {
    let store: AttachmentStore
    let state: AttachmentWindowState

    func makeNSView(context: Context) -> AttachmentPanelResponder { AttachmentPanelResponder(store: store, state: state) }

    func updateNSView(_ view: AttachmentPanelResponder, context: Context) {
        view.store = store
        guard let request = state.previewRequest else {
            if view.lastRequest != nil { view.dismiss(); view.lastRequest = nil }
            return
        }
        guard request.id != view.lastRequest,
              let window = view.window, window === request.window else { return }
        view.lastRequest = request.id
        Task { @MainActor in
            guard state.previewRequest?.id == request.id else { return }
            view.present(request)
        }
    }
}

/// Quick Look asks the key window's responder chain for its controller. Each
/// MFlow window has its own responder, file order and keyboard monitor.
@MainActor
final class AttachmentPanelResponder: NSView, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    var store: AttachmentStore
    let state: AttachmentWindowState
    var lastRequest: UUID?
    private var files: [MMFile] = []
    private var selectedIndex = 0
    private weak var panel: QLPreviewPanel?
    private weak var previousResponder: NSResponder?
    private var monitor: Any?
    private var observation: NSKeyValueObservation?
    private var fetch: Task<Void, Never>?
    private var opening: Task<Void, Never>?
    private var currentFileID: String?

    init(store: AttachmentStore, state: AttachmentWindowState = AttachmentWindowState()) {
        self.store = store
        self.state = state
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        store.bind(state, to: window)
        guard window != nil else {
            dismiss()
            return
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            if event.type == .leftMouseDown {
                self.state.mouseDown()
                return event
            }
            guard window.isKeyWindow, !(window.firstResponder is NSTextView), !(window.firstResponder is NSTextField) else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let focus = self.state
            let files = focus.selectedID != nil ? focus.selectedFiles : focus.hoveredFiles
            if event.keyCode == 49 && flags.isEmpty && focus.spaceOwner == nil,
               let file = files.first(where: { $0.id == (focus.selectedID ?? focus.hoveredID) }) {
                self.store.quickLook(file, among: files, in: focus); return nil
            }
            if event.charactersIgnoringModifiers == "c", flags == .command,
               let file = focus.selectedFiles.first(where: { $0.id == focus.selectedID }),
               self.store.info(for: file)?.isPlot == true {
                self.store.copyPNG(file); return nil
            }
            return event
        }
    }

    func present(_ request: AttachmentStore.PreviewRequest) {
        opening?.cancel()
        guard let window, window === request.window else { return }
        if let url = store.localFiles[request.file.id], FileManager.default.fileExists(atPath: url.path) {
            show(request)
            return
        }
        opening = Task {
            do {
                _ = try await store.url(for: request.file)
                guard !Task.isCancelled, state.previewRequest?.id == request.id,
                      window.isKeyWindow || panel?.isKeyWindow == true else { return }
                show(request)
            } catch {
                guard !Task.isCancelled, state.previewRequest?.id == request.id else { return }
                store.message = store.failures[request.file.id] ?? error.localizedDescription
            }
        }
    }

    private func show(_ request: AttachmentStore.PreviewRequest) {
        guard let window, window === request.window, let panel = QLPreviewPanel.shared() else { return }
        files = request.files
        selectedIndex = files.firstIndex(where: { $0.id == request.file.id }) ?? 0
        self.panel = panel
        if panel.isVisible, panel.currentController as? AttachmentPanelResponder === self {
            if currentFileID == request.file.id { panel.close(); return }
            panel.reloadData()
            panel.currentPreviewItemIndex = selectedIndex
            materialize(selectedIndex)
            return
        }
        previousResponder = window.firstResponder
        window.makeFirstResponder(self)
        panel.updateController()
        panel.makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        opening?.cancel()
        if let panel, panel.currentController as? AttachmentPanelResponder === self { panel.close() }
        fetch?.cancel()
        currentFileID = nil
        files = []
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { window != nil && !files.isEmpty }
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { takeControl(of: panel) }
    }

    private func takeControl(of panel: QLPreviewPanel) {
        self.panel = panel
        panel.dataSource = self
        panel.delegate = self
        observation = panel.observe(\.currentPreviewItemIndex, options: [.new]) { [weak self] _, change in
            guard let index = change.newValue else { return }
            Task { @MainActor in self?.materialize(index) }
        }
        panel.reloadData()
        panel.currentPreviewItemIndex = selectedIndex
        materialize(selectedIndex)
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { releaseControl(of: panel) }
    }

    private func releaseControl(of panel: QLPreviewPanel) {
        observation = nil
        fetch?.cancel(); fetch = nil
        panel.dataSource = nil; panel.delegate = nil
        self.panel = nil; currentFileID = nil
        if window?.firstResponder === self, let previousResponder { window?.makeFirstResponder(previousResponder) }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { files.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard files.indices.contains(index) else { return nil }
        let file = files[index]
        if let url = store.localFiles[file.id] { return url as NSURL }
        if index == panel.currentPreviewItemIndex {
            Task { @MainActor in self.materialize(index) }
        }
        return PendingPreview(name: file.name, error: store.failures[file.id])
    }

    private func materialize(_ index: Int) {
        guard files.indices.contains(index), let panel, panel.currentPreviewItemIndex == index else { return }
        let file = files[index]
        guard currentFileID != file.id else { return }
        currentFileID = file.id
        fetch?.cancel()
        guard store.localFiles[file.id] == nil else { return }
        fetch = Task {
            do { _ = try await store.url(for: file) } catch { /* The panel displays the transfer error in the pending item's title. */ }
            guard !Task.isCancelled, currentFileID == file.id, self.panel === panel else { return }
            panel.reloadData()
            panel.refreshCurrentPreviewItem()
        }
    }

    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        guard let window, let url = item?.previewItemURL,
              let file = files.first(where: { store.localFiles[$0.id] == url }) else { return .zero }
        let sources = state.previewSources.allObjects.filter {
            $0.fileID == file.id && $0.window === window && !$0.isHiddenOrHasHiddenAncestor && !$0.visibleSourceRect.isEmpty
        }
        guard let source = sources.first(where: \.preferred) ?? sources.first else { return .zero }
        return window.convertToScreen(source.convert(source.visibleSourceRect, to: nil))
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 49, 53:
            panel.close()
            return true
        case 123, 124, 125, 126:
            guard !files.isEmpty else { return false }
            let direction = [124, 125].contains(event.keyCode) ? 1 : -1
            let current = files.indices.contains(panel.currentPreviewItemIndex) ? panel.currentPreviewItemIndex : selectedIndex
            let index = max(0, min(files.count - 1, current + direction))
            selectedIndex = index
            panel.currentPreviewItemIndex = index
            materialize(index)
            return true
        default: return false
        }
    }
}

private final class PendingPreview: NSObject, QLPreviewItem {
    let previewItemURL: URL? = nil
    let previewItemTitle: String?
    init(name: String, error: String?) { previewItemTitle = error.map { "\(name) — \($0)" } ?? "Downloading \(name)…" }
}

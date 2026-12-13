import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ShareViewController: NSViewController {
    override func loadView() {
        view = NSHostingView(rootView: ShareForm(context: extensionContext))
        preferredContentSize = NSSize(width: 460, height: 320)
    }
}

private struct ShareForm: View {
    let context: NSExtensionContext?
    @State private var directory: TransferDirectory?
    @State private var selected: String?
    @State private var thread: String?
    @State private var message = ""
    @State private var urls: [URL] = []
    @State private var error: String?
    @State private var loaded = false
    @State private var scratch = URL.temporaryDirectory.appending(path: UUID().uuidString)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Send to MFlow").font(.title2.bold())
            if !urls.isEmpty {
                Text(urls.map(\.lastPathComponent).joined(separator: ", ")).lineLimit(2).foregroundStyle(.secondary)
            }
            SearchPicker(label: "Conversation", prompt: "Find a conversation",
                         value: destination.map { [$0.team, $0.name].compactMap { $0 }.joined(separator: " / ") } ?? "Choose…",
                         selection: selected, choices: {
                (directory?.destinations ?? []).map {
                    PickerChoice(id: $0.id, title: $0.name, detail: $0.team ?? "", aliases: $0.slug ?? "")
                }
            }) { selected = $0 }
            .disabled(directory?.destinations.isEmpty != false)
            if let threads = destination?.threads, !threads.isEmpty {
                ThreadPicker(threads: threads, selection: $thread)
            }
            TextField("Add a message", text: $message, axis: .vertical).lineLimit(2...5)
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            Spacer()
            HStack {
                Spacer()
                Button("Cancel") { cleanup(); context?.cancelRequest(withError: CancellationError()) }
                Button("Send", action: send).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(!loaded || destination == nil || (urls.isEmpty && message.isEmpty))
            }
        }
        .padding(20)
        .onChange(of: selected) { thread = nil }
        .task { await load() }
    }
    private var destination: TransferDestination? { directory?.destinations.first { $0.id == selected } }

    @MainActor private func load() async {
        do {
            let directory = try TransferMailbox.directory()
            self.directory = directory
            selected = directory.destinations.first?.id
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            for item in context?.inputItems.compactMap({ $0 as? NSExtensionItem }) ?? [] {
                for provider in item.attachments ?? [] {
                    let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
                    if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                        let data = try await provider.loadData(for: .fileURL)
                        guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else { continue }
                        let access = url.startAccessingSecurityScopedResource()
                        defer { if access { url.stopAccessingSecurityScopedResource() } }
                        let slot = scratch.appending(path: UUID().uuidString)
                        try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)
                        let copy = slot.appending(component: url.lastPathComponent)
                        try FileManager.default.copyItem(at: url, to: copy)
                        urls.append(copy)
                    } else if let type = types.first(where: { $0.conforms(to: .image) || $0.conforms(to: .pdf) }) {
                        let data = try await provider.loadData(for: type)
                        let copy = scratch.appending(component: UUID().uuidString).appendingPathExtension(type.preferredFilenameExtension ?? "data")
                        try data.write(to: copy); urls.append(copy)
                    } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                        message += String(decoding: try await provider.loadData(for: .plainText), as: UTF8.self)
                    }
                }
            }
            loaded = true
        } catch { self.error = error.localizedDescription }
    }
    private func cleanup() { try? FileManager.default.removeItem(at: scratch) }
    private func send() {
        guard let directory, let destination else { return }
        do {
            let id = try TransferMailbox.submit(files: urls, directory: directory, channel: destination,
                                               thread: thread, message: message)
            // The main app also drains submitted jobs on launch and on reconnect.
            DistributedNotificationCenter.default().postNotificationName(.init("com.paulgessinger.MFlow.delivery"),
                                                                         object: id.uuidString, userInfo: nil, deliverImmediately: true)
            context?.open(URL(string: "mflow://deliver/" + id.uuidString)!)
            cleanup()
            context?.completeRequest(returningItems: nil)
        } catch { self.error = error.localizedDescription }
    }
}

private extension NSItemProvider {
    @MainActor func loadData(for type: UTType) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            _ = loadDataRepresentation(forTypeIdentifier: type.identifier) { @Sendable bytes, error in
                if let bytes { continuation.resume(returning: bytes) }
                else { continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown)) }
            }
        }
    }
}

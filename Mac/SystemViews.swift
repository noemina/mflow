import AppKit
import MFlowCore
import SwiftUI

struct StatusInbox: View {
    let store: ChatStore
    let integration: WorkspaceIntegration
    @State private var selection: String?
    @State private var reply = ""
    private var active: InboxItem? { store.inbox.items.first { $0.id == selection } ?? store.inbox.items.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { integration.reveal(.inbox) } label: { Label("Inbox · \(store.inbox.conversationCount)", systemImage: "tray.full") }
                    .buttonStyle(.plain).font(.headline)
                Spacer()
                Text("⌃⌥M").foregroundStyle(.secondary).font(.caption)
            }
            if store.user == nil {
                Button("Sign in to Mattermost") { integration.reveal(.inbox) }
            } else if store.inbox.items.isEmpty {
                Label("You’re all caught up", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            } else {
                ForEach(store.inbox.items.prefix(5)) { item in
                    Button {
                        selection = item.id
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(item.title).fontWeight(.medium).lineLimit(1)
                                Spacer()
                                Text(String(item.unreadCount)).monospacedDigit()
                            }
                            MessageText(source: item.posts.last?.message ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }.padding(8).background(active?.id == item.id ? Color.accentColor.opacity(0.13) : .clear,
                                                 in: .rect(cornerRadius: 8))
                    }.buttonStyle(.plain)
                }
                if let active {
                    TextField("Reply to " + active.title, text: $reply)
                        .onSubmit {
                            let message = reply
                            Task { if await store.inbox.reply(message, to: active, markRead: false), reply == message { reply = "" } }
                        }
                    HStack {
                        Button("Open") { store.inbox.focusedItemID = active.id; integration.reveal(.inbox) }
                        Spacer()
                        Button("Mark read") { Task { await store.inbox.markRead(active) } }
                    }
                }
            }
            Divider()
            HStack {
                SettingsLink { Label("Settings", systemImage: "gearshape") }
                Spacer()
                Button("Quit MFlow") { NSApp.terminate(nil) }
            }.buttonStyle(.borderless).font(.caption)
        }.padding(14).frame(width: 330)
        .messageReferenceNavigation(store: store, open: integration.reveal)
    }
}

struct DockShareSheet: View {
    let store: ChatStore
    @Bindable var integration: WorkspaceIntegration
    @State private var channelID: String?
    @State private var thread: String?
    @State private var text = ""
    @State private var sending = false
    @State private var error: String?
    @State private var key = "dock-" + UUID().uuidString
    private var threads: [MMPost] {
        store.cachedPosts(in: channelID ?? "").filter { $0.rootID.isEmpty && $0.replyCount > 0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Send to Mattermost").font(.title2.weight(.semibold))
            Text(integration.shareFiles.map(\.lastPathComponent).joined(separator: ", ")).lineLimit(3)
            ConversationPicker(channels: store.channels, selection: channelID) { channelID = $0 }
                .disabled(sending)
            if !threads.isEmpty {
                ThreadPicker(threads: threads.map { post in
                    TransferThread(id: post.id, title: post.message.isEmpty ? post.files.first?.name ?? "Attachment" : post.message)
                }, selection: $thread)
                .disabled(sending)
            }
            TextField("Add a message", text: $text, axis: .vertical).lineLimit(2...6)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { integration.showShare = false }.keyboardShortcut(.cancelAction).disabled(sending)
                Button("Send") { Task { await send() } }.keyboardShortcut(.defaultAction)
                    .disabled(channelID == nil || sending || integration.shareFiles.isEmpty)
            }
        }.padding(22).frame(width: 420)
        .onAppear { channelID = store.selectedID ?? store.channels.first?.id }
        .onChange(of: channelID) { thread = nil }
        .interactiveDismissDisabled(sending)
        .onDisappear {
            store.attachments.removeStaged(store.attachments.staged(for: key), for: key)
            integration.shareFiles = []
        }
    }

    private func send() async {
        guard let channelID else { return }
        sending = true
        defer { sending = false }
        do {
            if store.attachments.staged(for: key).isEmpty {
                try await store.attachments.stage(urls: integration.shareFiles, for: key)
            }
            _ = try await store.post(text: text, channelID: channelID, rootID: thread, stagingKey: key)
            integration.showShare = false
        } catch is BroadcastCancelled { return }
        catch { self.error = error.localizedDescription }
    }
}

extension MMChannel {
    var pickerChoice: PickerChoice {
        PickerChoice(id: id, title: workspaceTitle, detail: teamDisplayName ?? "",
                     aliases: [name, "#" + name, teamSlug ?? ""].joined(separator: " "), symbol: channelSymbol)
    }
}

struct ConversationPicker: View {
    let channels: [MMChannel]
    let selection: String?
    let pick: (String) -> Void

    var body: some View {
        let channel = channels.first { $0.id == selection }
        SearchPicker(label: "Conversation", prompt: "Find a conversation",
                     value: channel.map { [$0.teamDisplayName, $0.workspaceTitle].compactMap { $0 }.joined(separator: " / ") } ?? "Choose…",
                     selection: selection, choices: { channels.map(\.pickerChoice) }, pick: pick)
            .disabled(channels.isEmpty)
    }
}

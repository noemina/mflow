import MFlowCore
import SwiftUI

extension FollowLevel {
    var title: String {
        switch self {
        case .everything: "Follow everything"
        case .mentions: "Mentions and threads"
        case .quiet: "Quiet"
        case .muted: "Muted"
        }
    }
    var symbol: String {
        switch self { case .everything: "bell.fill"; case .mentions: "at"; case .quiet: "bell.badge"; case .muted: "bell.slash" }
    }
    var explanation: String {
        switch self {
        case .everything: "Every message appears in your Inbox. New threads are followed automatically."
        case .mentions: "Mentions, keywords and followed threads appear in your Inbox."
        case .quiet: "Only direct @mentions appear in your Inbox. The channel stays unbolded."
        case .muted: "The channel stays quiet and moves to the bottom of the sidebar."
        }
    }
    fileprivate var shortcut: KeyEquivalent {
        switch self { case .everything: "1"; case .mentions: "2"; case .quiet: "3"; case .muted: "4" }
    }
}

struct FollowLevelPicker: View {
    let store: InboxStore
    let channel: MMChannel
    @State private var open = false
    @State private var saving = false
    var body: some View {
        if !InboxStore.isDirect(channel) {
            let current = store.level(for: channel)
            Button { open.toggle() } label: { Label(current.title, systemImage: current.symbol) }
                .modifier(ConversationControlHover())
                .disabled(store.memberships[channel.id] == nil || saving)
                .help("Choose what reaches your Inbox")
                .popover(isPresented: $open) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("# " + channel.displayName).font(.headline)
                        Text("Choose what reaches your Inbox.").font(.callout).foregroundStyle(.secondary)
                        ForEach(Array(FollowLevel.allCases.enumerated()), id: \.element) { index, level in
                            Button { apply(level) } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: current == level ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(current == level ? Color.accentColor : .secondary)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(level.title).fontWeight(.semibold)
                                        Text(level.explanation).font(.callout).foregroundStyle(.secondary)
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                    Text("⌥⌘\(index + 1)").font(.caption).foregroundStyle(.secondary)
                                }.padding(10).contentShape(Rectangle())
                                    .background(current == level ? Color.accentColor.opacity(0.1) : .clear,
                                                in: RoundedRectangle(cornerRadius: 9))
                                    .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(current == level ? Color.accentColor : .secondary.opacity(0.22)) }
                            }.buttonStyle(.plain).disabled(saving)
                        }
                        if let problem = store.errorMessage {
                            Text(verbatim: problem).foregroundStyle(.red).font(.callout)
                        }
                    }.padding(16).frame(width: 350)
                }
                .background {
                    ForEach(FollowLevel.allCases, id: \.self) { level in
                        Button(level.title) { apply(level) }.keyboardShortcut(level.shortcut, modifiers: [.option, .command])
                    }.frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
                }
        }
    }
    private func apply(_ level: FollowLevel) {
        guard !saving else { return }
        saving = true
        Task {
            await store.setLevel(level, for: channel)
            saving = false
            if store.level(for: channel) == level { open = false }
        }
    }
}

struct InboxSettingsView: View {
    @Bindable var store: InboxStore
    @State private var keywordDraft = ""
    @State private var isSaving = false
    var body: some View {
        Form {
            Section("Inbox") {
                LabeledContent("Direct and group messages", value: "Always in Inbox")
                Picker("Channels I join", selection: $store.settings.newChannelLevel) {
                    ForEach(FollowLevel.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Order", selection: $store.settings.directFirst) {
                    Text("Direct first, then oldest unread").tag(true); Text("Oldest unread first").tag(false)
                }
                Picker("Collapse long conversations", selection: $store.settings.collapseThreshold) {
                    Text("After 10 new messages").tag(10); Text("After 25 new messages").tag(25); Text("Never").tag(0)
                }
                Toggle("Show Inbox count on the Dock icon", isOn: $store.settings.showBadge)
            }
            Section("Keywords that count as a mention") {
                HStack {
                    TextField("Comma-separated keywords", text: $keywordDraft)
                        .onSubmit(saveKeywords)
                    Button("Save", action: saveKeywords).disabled(isSaving || keywordDraft == store.keywords)
                }
                if let issue = store.errorMessage { Text(verbatim: issue).font(.caption).foregroundStyle(.secondary) }
            }
            Section("Notifications") {
                Toggle("Enable Notifications", isOn: $store.settings.notificationsEnabled)
                Picker("Default notification behaviour", selection: $store.settings.focusMode) {
                    ForEach(InboxFocusMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .disabled(!store.settings.notificationsEnabled)
                Text("Choose an MFlow filter for each Focus in System Settings → Focus.").foregroundStyle(.secondary).font(.callout)
            }
        }.formStyle(.grouped)
            .navigationTitle("Inbox settings")
            .frame(minWidth: 450, minHeight: 430)
            .onChange(of: store.keywords, initial: true) { _, value in keywordDraft = value }
    }
    private func saveKeywords() {
        guard !isSaving else { return }
        isSaving = true
        Task { await store.updateKeywords(keywordDraft); isSaving = false }
    }
}

import MFlowCore
import SwiftUI

struct InboxSettingsView: View {
    let workspace: ChatStore
    @State private var signOut = SignOutPrompt()
    @State private var keywordDraft = ""
    @State private var isSaving = false
    var body: some View {
        @Bindable var store = workspace.inbox
        @Bindable var updates = UpdateCheck.shared
        Form {
            if let user = workspace.user {
                Section("Account") {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: user.displayName).fontWeight(.medium).lineLimit(1)
                            if let host = workspace.client?.server.host {
                                Text(verbatim: host).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer()
                        Button("Sign Out…") { signOut.request(in: workspace) }
                    }
                }
            }
            Section("Inbox") {
                LabeledContent("Direct and group messages", value: "Always in Inbox")
                Text("Automatic includes all messages from favorites, plus mentions and followed threads from other channels. Use the tray in a channel to change its Inbox setting on this Mac.")
                    .font(.callout).foregroundStyle(.secondary)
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
            Section("Updates") {
                Toggle("Automatically check for updates", isOn: $updates.automatic)
                Toggle("Automatically download and install updates", isOn: $updates.installAutomatically)
                    .disabled(!updates.automatic)
                Text("MFlow checks daily. Automatic updates install when you quit the app.")
                    .foregroundStyle(.secondary).font(.callout)
            }
        }.formStyle(.grouped)
            .navigationTitle("Settings")
            .signOutConfirmation(store: workspace, prompt: $signOut)
            .frame(minWidth: 450, minHeight: 520)
            .onChange(of: store.keywords, initial: true) { _, value in keywordDraft = value }
    }
    private func saveKeywords() {
        guard !isSaving else { return }
        isSaving = true
        Task { await workspace.inbox.updateKeywords(keywordDraft); isSaving = false }
    }
}

@MainActor
struct SignOutPrompt {
    var isPresented = false

    mutating func request(in store: ChatStore) {
        if store.unsentSummary != nil { isPresented = true }
        else { Task { await store.signOut() } }
    }
}

extension View {
    func signOutConfirmation(store: ChatStore, prompt: Binding<SignOutPrompt>) -> some View {
        self
            .alert("Discard unsent work and sign out?", isPresented: prompt.isPresented) {
                Button("Cancel", role: .cancel) {}
                Button("Discard and Sign Out", role: .destructive) { Task { await store.signOut() } }
            } message: {
                Text("Signing out removes " + (store.unsentSummary ?? "your unsent work") + " from this Mac.")
            }
            .onChange(of: store.localAccount) { prompt.wrappedValue.isPresented = false }
    }
}

struct InboxRulePicker: View {
    let store: InboxStore
    let channel: MMChannel
    var compact = false

    var body: some View {
        let rule = store.rule(for: channel)
        let automatic = InboxRule.automatic.resolved(favorite: store.favorites.byTeam[channel.teamID]?.contains(channel.id) == true, direct: false)
        Menu {
            Picker("Include in Inbox on this Mac", selection: Binding(get: { rule }, set: { value in
                Task { await store.setRule(value, for: channel) }
            })) {
                ForEach(InboxRule.allCases, id: \.self) { option in
                    Text(option == .automatic ? "Automatic · \(automatic.title)" : option.title).tag(option)
                }
            }.pickerStyle(.inline)
        } label: {
            Label(compact ? "Inbox" : "Inbox · \(rule.title)", systemImage: rule == .off ? "tray" : "tray.fill")
        }
        .menuIndicator(compact ? .hidden : .visible)
        .background {
            if compact && !channel.isDM {
                ForEach(Array(InboxRule.allCases.enumerated()), id: \.element) { index, option in
                    Button(option.title) { Task { await store.setRule(option, for: channel) } }
                        .keyboardShortcut(KeyEquivalent(Character(String(index))), modifiers: [.option, .command])
                }.frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            }
        }
        .help(channel.isDM ? "Direct and group messages are always in Inbox"
              : "Inbox on this Mac · \(rule == .automatic ? "Automatic · " + automatic.title : rule.title)")
    }
}

struct DesktopAlertPicker: View {
    let store: ChatStore
    let channel: MMChannel

    var body: some View {
        let inbox = store.inbox
        let properties = inbox.memberships[channel.id]?.notifyProps ?? [:]
        let current = DesktopAlerts(props: properties)
        let muted = current == .inherited && properties["mark_unread"] == "mention"
        Menu {
            if muted { Text("Muted in Mattermost") }
            Picker("Mattermost desktop notifications", selection: Binding(get: { current }, set: { value in
                Task { await inbox.setDesktopAlerts(value, for: channel) }
            })) {
                ForEach(DesktopAlerts.allCases, id: \.self) { alert in Text(alert.title).tag(alert) }
            }.pickerStyle(.inline)
        } label: {
            Label("Desktop notifications", systemImage: muted || current == .none ? "bell.slash" : "bell")
        }.menuIndicator(.hidden)
        .disabled(store.isOffline || inbox.savingNotifications || inbox.memberships[channel.id] == nil)
        .help("Mattermost desktop notifications · \(current.title)")
    }
}

struct InboxExplanation: View {
    let store: ChatStore
    let item: InboxItem
    @State private var open = false

    var body: some View {
        Menu {
            Button("Why is this in my Inbox?", systemImage: "info.circle") { open = true }
            Button("Mark unread") { Task { await store.inbox.keepUnread(item) } }
        } label: {
            Label("More actions", systemImage: "ellipsis")
        }
            .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .help(item.explanations.map(\.explanation).joined(separator: "\n"))
            .popover(isPresented: $open) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Why this is in your Inbox").font(.headline)
                    ForEach(item.explanations, id: \.self) { reason in
                        Text(reason.explanation).fixedSize(horizontal: false, vertical: true)
                    }
                    if !item.channel.isDM {
                        Divider()
                        InboxRulePicker(store: store.inbox, channel: item.channel)
                        FavoriteControl(store: store, channel: item.channel)
                    }
                }.frame(width: 270, alignment: .leading).padding(16)
            }
    }
}

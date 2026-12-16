import AppKit
import CoreSpotlight
import MFlowCore
import SwiftUI

@main
@MainActor
enum MFlowLaunch {
    static func main() {
        guard isTranslocated(Bundle.main.bundleURL) else {
            MFlowApp.main()
            return
        }

        NSApplication.shared.activate()
        let alert = NSAlert()
        alert.messageText = "Move MFlow to Applications"
        alert.informativeText = "macOS is running MFlow from a temporary location that can disappear while the app is open. Quit MFlow, drag it to Applications in Finder, then open it from there."
        alert.addButton(withTitle: "Quit")
        alert.runModal()
    }

    // Match the system mount layout, so ordinary builds can run from any directory.
    nonisolated static func isTranslocated(_ bundle: URL) -> Bool {
        let mount = bundle.deletingLastPathComponent().deletingLastPathComponent()
        return mount.deletingLastPathComponent().lastPathComponent == "AppTranslocation"
            && UUID(uuidString: mount.lastPathComponent) != nil
            && bundle.deletingLastPathComponent().lastPathComponent == "d"
    }
}

@MainActor
struct MFlowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = ChatStore(disk: WorkspaceDisk())
    @State private var integration = WorkspaceIntegration.shared
    @State private var updates = UpdateCheck.shared
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        workspaceWindows
            .commands {
                CommandGroup(after: .appInfo) {
                    Button("Check for Updates…") { updates.check() }
                        .disabled(!updates.canCheck)
                    Button("What’s New…") { openWindow(id: "release-notes") }
                }
                CommandGroup(after: .newItem) {
                    Button("New Direct Message") {
                        openWindow(id: "inbox")
                        NotificationCenter.default.post(name: .mflowCompose, object: nil)
                    }.keyboardShortcut("n")
                    .disabled(store.user == nil)
                    Button("New Channel…") {
                        openWindow(id: "inbox")
                        NotificationCenter.default.post(name: .mflowNewChannel, object: nil)
                    }.disabled(store.user == nil)
                    Button("New Conversation Window…") {
                        openWindow(id: "conversation")
                    }
                    .keyboardShortcut("n", modifiers: [.command, .option])
                    .disabled(store.user == nil)
                }
                CommandGroup(after: .sidebar) {
                    Button("Threads") { go(.threads) }.keyboardShortcut("2")
                    Button("Files") { if store.user != nil { integration.reveal(.files) } }.keyboardShortcut("3")
                    Button("Saved") { go(.saved) }.keyboardShortcut("4")
                    Button("Drafts") { go(.drafts) }.keyboardShortcut("5")
                    Divider()
                    TeamReadMenu(store: store)
                }
                CommandGroup(after: .appSettings) {
                    Button("Sign Out…") {
                        openWindow(id: "inbox")
                        NotificationCenter.default.post(name: .mflowSignOut, object: nil)
                    }.disabled(store.user == nil)
                }
            }
        Window("What’s New in MFlow", id: "release-notes") { ReleaseHistoryView() }
            .defaultSize(width: 560, height: 600)
        Settings { InboxSettingsView(workspace: store) }
    }

    private func go(_ destination: WorkspaceDestination) {
        guard store.user != nil else { return }
        openWindow(id: "inbox")
        store.navigate(destination)
    }

    @SceneBuilder private var workspaceWindows: some Scene {
        Window("MFlow", id: "inbox") {
            WorkspaceRoot(store: store, integration: integration)
                .background { WorkspaceWindowAnchor(main: true) }
                .modifier(WorkspaceStartup(store: store, integration: integration))
                .onOpenURL { integration.handle($0) }
                .onContinueUserActivity("com.apple.corespotlightitem") { activity in
                    if let key = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String, let url = URL(string: key) {
                        integration.handle(url)
                    }
                }
        }
        .defaultSize(width: 1240, height: 790)
        .defaultLaunchBehavior(.presented)
        WindowGroup("Conversation", id: "conversation", for: JumpRoute.self) { route in
            ConversationWindow(store: store, route: route)
                .frame(minWidth: 440, minHeight: 420)
                .modifier(WorkspaceStartup(store: store, integration: integration))
        }
        .defaultSize(width: 880, height: 690)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }
}

private struct ConversationWindow: View {
    let store: ChatStore
    @Binding var route: JumpRoute?
    @State private var ready = false

    var body: some View {
        ZStack {
            if ready || route != nil {
                if store.user != nil {
                    WorkspaceSecondaryView(store: store, route: route ?? .inbox, windowRoute: $route)
                        .attachmentPreview(store.attachments)
                        .environment(store.avatars)
                        .environment(store.emoji)
                } else { SignInView(store: store) }
            } else { Color.clear }
        }
        .background {
            WorkspaceWindowAnchor(route: route) { restored in
                if route == nil { route = restored }
                ready = true
            }
        }
    }
}

extension WorkspaceTeam {
    var markReadCommandTitle: String { "Mark \(name) as Read…" }
}

private struct TeamReadMenu: View {
    let store: ChatStore

    var body: some View {
        let teams = store.workspaceTeams
        Group {
            if teams.count == 1, let team = teams.first {
                Button(team.markReadCommandTitle) { store.requestTeamRead(team) }
            } else {
                Menu("Mark Team as Read") {
                    ForEach(teams, id: \.id) { team in
                        Button("\(team.name)…") { store.requestTeamRead(team) }
                    }
                }
            }
        }
        .disabled(teams.isEmpty || store.isOffline || store.markingTeamRead)
    }
}

private struct WorkspaceStartup: ViewModifier {
    let store: ChatStore
    let integration: WorkspaceIntegration
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear {
            guard NSClassFromString("XCTestCase") == nil, !ProcessInfo.processInfo.environment.keys.contains("XCTestConfigurationFilePath") else { return }
            integration.openInbox = { openWindow(id: "inbox") }
            integration.start(store: store)
            UpdateCheck.shared.start()
            Task {
                await store.start()
                guard !store.isRestoring, let account = store.localAccount else { return }
                // Open a separate scene per saved frame, even for duplicate destinations.
                WorkspaceWindows.shared.restore(account: account) { openWindow(id: "conversation") }
            }
        }
    }
}

private struct WorkspaceRoot: View {
    let store: ChatStore
    @Bindable var integration: WorkspaceIntegration

    var body: some View {
        Group {
            if store.user == nil { SignInView(store: store) }
            else { ConversationView(store: store, requestedRoute: $integration.pendingRoute) }
        }
        .frame(minWidth: 720, minHeight: 480)
        .attachmentPreview(store.attachments)
        .environment(store.avatars)
        .environment(store.emoji)
        .task(id: store.selectionVersion) { if store.selectedID != nil { await store.reloadPosts() } }
        .sheet(isPresented: Binding(get: { integration.showShare && store.user != nil },
                                    set: { integration.showShare = $0 })) {
            DockShareSheet(store: store, integration: integration)
        }
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        guard let store = WorkspaceIntegration.shared.store else { return }
        if let account = store.localAccount { WorkspaceWindows.shared.save(account: account) }
        try? store.saveNow()
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        if !files.isEmpty { WorkspaceIntegration.shared.presentShare(files) }
        for url in urls where !url.isFileURL { WorkspaceIntegration.shared.handle(url) }
    }
}

private struct SignInView: View {
    @AppStorage("serverAddress") private var address = ""
    @AppStorage("loginProvider") private var provider = DesktopLogin.Provider.gitlab
    @State private var discovery: (server: URL, options: [DesktopLogin.Option]?)?
    let store: ChatStore

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                .resizable()
                .scaledToFit()
                .frame(width: 82, height: 82)
                .accessibilityHidden(true)
            Text("MFlow")
                .font(.system(size: 34, weight: .semibold))
                .padding(.top, 14)
            Text("Mattermost")
                .font(.title3)
                .foregroundStyle(.secondary)
                .padding(.top, 2)

            VStack(spacing: 12) {
                if store.isRestoring {
                    ProgressView().controlSize(.small).accessibilityLabel("Restoring your session")
                } else if store.isSigningIn {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Completing sign-in…")
                    }
                    Button("Cancel", action: store.cancelSignIn)
                } else {
                    let server = DesktopLogin.serverURL(address)
                    TextField("Mattermost server", text: $address, prompt: Text("chat.example.com"))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 280)
                        .task(id: server) {
                            discovery = nil
                            guard let server else { return }
                            do {
                                try await Task.sleep(for: .milliseconds(600))
                                let options = try await DesktopLogin.providers(for: server)
                                guard !Task.isCancelled else { return }
                                if let first = options.first, !options.contains(where: { $0.provider == provider }) {
                                    provider = first.provider
                                }
                                discovery = (server, options)
                            } catch {
                                if !Task.isCancelled { discovery = (server, nil) }
                            }
                        }
                    if let server {
                        if let discovery, discovery.server == server {
                            signInControls(server: server, options: discovery.options)
                        } else {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text("Checking sign-in options…")
                            }
                        }
                    } else {
                        Text(address.isEmpty ? "Enter your Mattermost server to find sign-in options." :
                                "Enter an HTTPS hostname without a path or custom port.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.top, 30)

            if let message = store.errorMessage {
                Text(verbatim: message)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .frame(maxWidth: 380)
                    .padding(.top, 18)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func signInControls(server: URL, options: [DesktopLogin.Option]?) -> some View {
        let detected = options ?? []
        let choices = detected.isEmpty ? DesktopLogin.Option.manual : detected
        if detected.isEmpty {
            Text(options == nil ? "Couldn’t check sign-in options. Choose a provider manually." :
                    "No supported provider advertised. Choose one manually if available.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        if choices.count > 1 {
            Picker("Sign in with", selection: $provider) {
                ForEach(choices, id: \.provider) { option in
                    Text(verbatim: option.label).tag(option.provider)
                }
            }
            .frame(width: 280)
        }
        if let choice = choices.first(where: { $0.provider == provider }) ?? choices.first {
            Button {
                store.signIn(server: server, provider: choice.provider)
            } label: {
                Label(choices.count == 1 ? "Sign in with \(choice.label)" : "Sign in with browser",
                      systemImage: "arrow.up.forward.app")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
    }
}

import AppKit
import SwiftUI

@main
@MainActor
struct MFlowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = ChatStore()

    var body: some Scene {
        Window("MFlow", id: "inbox") {
            Group {
                if store.user == nil {
                    SignInView(store: store)
                } else {
                    ConversationView(store: store)
                }
            }
            .frame(minWidth: 660, minHeight: 440)
            .task(id: store.user?.id) { await store.watchChannels() }
            .task(id: store.selectedID) { await store.watchConversation() }
        }
        .defaultSize(width: 960, height: 640)
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

private struct SignInView: View {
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
            Text("CERN Mattermost")
                .font(.title3)
                .foregroundStyle(.secondary)
                .padding(.top, 2)

            VStack(spacing: 12) {
                if store.isSigningIn {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Completing sign-in…")
                    }
                    Button("Cancel", action: store.cancelSignIn)
                } else {
                    Button(action: store.signIn) {
                        Label("Sign in with CERN", systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    Text("Use CERN Single Sign-On in your browser.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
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
}

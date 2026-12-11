import AppKit
import MFlowCore
import SwiftUI

struct ChannelComposer: View {
    let store: ChatStore
    let key: String
    let channelID: String
    let rootID: String?
    let placeholder: String
    @Binding var text: String
    let isSending: Bool
    let send: () async -> Void
    var autofocus = true
    var latestPosts: [MMPost] = []
    @State private var suggestions: [MMUser] = []
    @State private var editorHeight: CGFloat = 32
    @State private var editRequest: UUID?
    @State private var choosingEmoji = false
    @State private var emojiInsertion: ComposerInsertion?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RemoteDraftAttachments(store: store, key: key)
            if store.draftRequiresMattermost(in: key) {
                Text("Send this draft in Mattermost to preserve its message options.").font(.caption)
            }
            StagedAttachmentStrip(store: store.attachments, key: key)
            if !suggestions.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(suggestions) { person in
                            Button("@\(person.username)") {
                                if let start = text.range(of: "@", options: .backwards)?.lowerBound {
                                    text.replaceSubrange(start..., with: "@\(person.username) ")
                                }
                            }.buttonStyle(.borderless)
                        }
                    }.padding(.horizontal, 6)
                }.scrollIndicators(.hidden)
            }
            HStack(alignment: .bottom, spacing: 6) {
                Button { store.attachments.pickFiles(for: key) } label: {
                    Image(systemName: "plus").font(.system(size: 13, weight: .semibold))
                        .frame(width: 28, height: 28).background(.quaternary, in: Circle()).contentShape(Circle())
                }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Attach files").help("Attach files")
                ZStack(alignment: .topLeading) {
                    if text.isEmpty { Text(placeholder).foregroundStyle(.secondary).lineLimit(1).padding(.top, 3).allowsHitTesting(false) }
                    ComposerEditor(text: $text, height: $editorHeight, accessibleName: placeholder,
                                   autofocus: autofocus, insertion: $emojiInsertion, editLast: {
                        if !isSending { editRequest = UUID() }
                    }, submit: {
                        if canSend { Task { await send() } }
                    }, pasteFiles: { store.attachments.pasteFiles(for: key) })
                    // Grow with the wrapped text for about nine lines, then scroll.
                    .frame(height: min(160, max(22, editorHeight)))
                }.padding(.vertical, 3)
                ComposerPreviewButton(text: text)
                Button { choosingEmoji = true } label: {
                    Image(systemName: "face.smiling").font(.system(size: 15)).frame(width: 28, height: 28).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Insert emoji").help("Insert emoji")
                    .popover(isPresented: $choosingEmoji) {
                        VStack {
                            EmojiChooser { name in
                                choosingEmoji = false
                                emojiInsertion = ComposerInsertion(text: EmojiChooser.symbol(for: name))
                            }
                            Button("Emoji & Symbols…") {
                                choosingEmoji = false
                                NSApp.orderFrontCharacterPalette(nil)
                            }.buttonStyle(.link).padding(.bottom, 10)
                        }
                    }
                Button { Task { await send() } } label: {
                    ZStack {
                        if isSending { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold)).foregroundStyle(.white) }
                    }
                    .frame(width: 28, height: 28)
                    .background(canSend ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Circle()).contentShape(Circle())
                }.buttonStyle(.plain).disabled(!canSend).accessibilityLabel("Send").help("Send (Return)")
            }
        }.padding(.horizontal, 8).padding(.vertical, 7)
            .glassEffect(.regular, in: .rect(cornerRadius: 21))
            .task(id: mentionQuery) {
                suggestions = []
                guard let term = mentionQuery, let client = store.client else { return }
                do {
                    try await Task.sleep(for: .milliseconds(200))
                    let matches = try await client.searchPeople(term, channelID: channelID)
                    try Task.checkCancellation()
                    suggestions = Array(matches.prefix(6))
                } catch {}
            }
            .onChange(of: text) { _, value in
                if !value.isEmpty {
                    editRequest = nil
                    store.publishTyping(channelID: channelID, rootID: rootID)
                }
            }
            .modifier(EditLastMessage(store: store, channelID: channelID, rootID: rootID, latestPosts: latestPosts,
                                      request: $editRequest))
    }
    private var canSend: Bool {
        !isSending && !store.draftRequiresMattermost(in: key) && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !store.attachments.staged(for: key).isEmpty || !store.draftFileIDs(in: key).isEmpty)
    }
    private var mentionQuery: String? {
        guard let last = text.components(separatedBy: .whitespacesAndNewlines).last, last.first == "@", last.count > 1 else { return nil }
        return String(last.dropFirst())
    }
}

struct ComposerPreviewButton: View {
    let text: String
    @State private var showing = false
    @State private var contentHeight: CGFloat = 60

    var body: some View {
        Button { showing.toggle() } label: {
            Image(systemName: "eye").font(.system(size: 15)).frame(width: 28, height: 28).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Preview message")
            .help("Preview message").disabled(text.isEmpty)
            .popover(isPresented: $showing, arrowEdge: .top) {
                ScrollView {
                    ChannelMarkdown(text: text).frame(maxWidth: .infinity, alignment: .leading).padding()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .frame(width: 340, height: min(300, max(44, contentHeight)))
            }
    }
}

struct EditLastMessage: ViewModifier {
    let store: ChatStore
    let channelID: String
    let rootID: String?
    var latestPosts: [MMPost] = []
    @Binding var request: UUID?
    @State private var post: MMPost?
    @State private var error: String?

    func body(content: Content) -> some View {
        content.task(id: request) {
            guard request != nil, let user = store.user, let client = store.client else { return }
            defer { if !Task.isCancelled { request = nil } }
            do {
                func latestEditable(in posts: [MMPost]) -> MMPost? {
                    posts.last { post in
                        let inComposer = rootID.map { post.rootID == $0 || post.id == $0 } ?? post.rootID.isEmpty
                        return inComposer && post.channelID == channelID && post.userID == user.id
                            && post.type.isEmpty && post.pendingPostID != post.id
                    }
                }
                var candidate = latestEditable(in: latestPosts)
                if candidate == nil, let rootID {
                    candidate = latestEditable(in: try await client.thread(rootID))
                } else if candidate == nil {
                    var before: String?
                    repeat {
                        let page = try await client.postPage(in: channelID, before: before)
                        try Task.checkCancellation()
                        candidate = latestEditable(in: page.posts)
                        let next = page.posts.first?.id
                        guard page.hasOlder, let next, next != before else { break }
                        before = next
                    } while candidate == nil
                }
                try Task.checkCancellation()
                guard store.client === client else { return }
                if let candidate { post = candidate }
                else { error = "You haven’t sent a message in this conversation yet." }
            } catch {
                if !Task.isCancelled, store.client === client { self.error = error.localizedDescription }
            }
        }
        .sheet(item: $post) { EditMessageSheet(store: store, post: $0) }
        .alert("Edit last message", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }
}

struct EditMessageSheet: View {
    let store: ChatStore
    let post: MMPost
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var saving = false
    @State private var error: String?
    @FocusState private var focused: Bool

    init(store: ChatStore, post: MMPost) {
        self.store = store
        self.post = post
        _text = State(initialValue: post.message)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit message").font(.headline)
            TextEditor(text: $text).focused($focused).frame(minHeight: 110).font(.body)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            HStack {
                ComposerPreviewButton(text: text)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    saving = true
                    Task {
                        defer { saving = false }
                        do { try await store.editMessage(text, postID: post.id); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && post.files.isEmpty && post.fileIDs.isEmpty)
            }
        }
        .disabled(saving).interactiveDismissDisabled(saving).padding(18).frame(width: 420)
        .onAppear { focused = true }
    }
}

struct RemoteDraftAttachments: View {
    let store: ChatStore
    let key: String

    var body: some View {
        ForEach(store.draftFileIDs(in: key), id: \.self) { id in
            let name = store.drafts[key]?.base?.files.first { $0.id == id }?.name ?? "Attached file"
            HStack {
                Label(name, systemImage: "paperclip")
                Button { store.removeDraftAttachment(id, in: key) } label: {
                    Image(systemName: "xmark.circle")
                }.buttonStyle(.borderless).accessibilityLabel("Remove \(name)")
            }.font(.caption)
        }
    }
}

private struct ComposerInsertion {
    let id = UUID()
    let text: String
}

private struct ComposerEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    let accessibleName: String
    let autofocus: Bool
    @Binding var insertion: ComposerInsertion?
    let editLast: () -> Void
    let submit: () -> Void
    let pasteFiles: () -> Void

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerEditor
        init(_ parent: ComposerEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
        }
    }

    final class Editor: NSTextView {
        var editLast: (() -> Void)?
        var handledInsertion: UUID?
        var wantsFocus = false
        var needsFocus = false
        func focusWhenAttached() {
            guard wantsFocus, needsFocus, window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.wantsFocus, self.needsFocus, let window = self.window else { return }
                self.needsFocus = false
                window.makeFirstResponder(self)
            }
        }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); focusWhenAttached() }
        var submit: (() -> Void)?
        var pasteFiles: (() -> Void)?
        var heightChanged: ((CGFloat) -> Void)?
        private var reportedHeight: CGFloat = 0

        /// Height of the text as wrapped at the current width, including the insets.
        func reportHeight() {
            let width = bounds.width - textContainerInset.width * 2
            guard width > 0, let font else { return }
            // A trailing newline starts a line that the measurement would otherwise leave out.
            let measured = string.isEmpty || string.hasSuffix("\n") ? string + " " : string
            let rect = NSAttributedString(string: measured, attributes: [.font: font])
                .boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                              options: [.usesLineFragmentOrigin, .usesFontLeading])
            let height = ceil(rect.height) + textContainerInset.height * 2
            guard height != reportedHeight else { return }
            reportedHeight = height
            heightChanged?(height)
        }
        override func didChangeText() { super.didChangeText(); reportHeight() }
        override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); reportHeight() }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 126, string.isEmpty, !hasMarkedText(),
               event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) {
                editLast?()
            } else if [36, 76].contains(event.keyCode), !event.modifierFlags.contains(.shift), !hasMarkedText() {
                submit?()
            } else { super.keyDown(with: event) }
        }
        override func paste(_ sender: Any?) {
            let board = NSPasteboard.general
            if board.availableType(from: [.fileURL, .pdf, .png, .tiff]) != nil { pasteFiles?() }
            else { pasteAsPlainText(sender) }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let editor = Editor()
        editor.isRichText = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.font = .preferredFont(forTextStyle: .body)
        editor.textColor = .textColor
        editor.textContainerInset = NSSize(width: 0, height: 3)
        editor.textContainer?.lineFragmentPadding = 0
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.delegate = context.coordinator
        scroll.documentView = editor
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? Editor else { return }
        context.coordinator.parent = self
        if editor.wantsFocus != autofocus {
            editor.wantsFocus = autofocus
            editor.needsFocus = autofocus
            editor.focusWhenAttached()
        }
        editor.editLast = editLast
        editor.submit = submit
        editor.pasteFiles = pasteFiles
        editor.heightChanged = { value in
            // Reported during layout or a view update, so apply it afterwards.
            DispatchQueue.main.async { if height != value { height = value } }
        }
        editor.setAccessibilityLabel(accessibleName)
        if editor.string != text {
            editor.string = text
            editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }
        if let insertion, editor.handledInsertion != insertion.id {
            editor.handledInsertion = insertion.id
            DispatchQueue.main.async { [weak editor] in
                guard let editor, let window = editor.window else { return }
                window.makeFirstResponder(editor)
                editor.insertText(insertion.text, replacementRange: editor.selectedRange())
                if self.insertion?.id == insertion.id { self.insertion = nil }
            }
        }
        editor.reportHeight()
    }
}

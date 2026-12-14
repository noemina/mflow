import SwiftUI
import MFlowCore

struct InboxSelection {
    var focusedID: String?
    var filter: InboxKind?

    /// The groups of the Inbox list, top to bottom.
    static let order: [InboxKind] = [.direct, .mentions, .thread, .following]

    /// Items in the order the list shows them: grouped by kind, each group in the store's order.
    func filtered(_ items: [InboxItem]) -> [InboxItem] {
        Self.order.filter { filter == nil || $0 == filter }.flatMap { kind in items.filter { $0.kind == kind } }
    }
    func active(_ items: [InboxItem]) -> InboxItem? {
        let displayed = filtered(items)
        return displayed.first { $0.id == focusedID } ?? displayed.first
    }
    static func previewFile(in files: [MMFile], hovered: String?, selected: String?) -> MMFile? {
        files.first { $0.id == hovered } ?? files.first { $0.id == selected } ?? files.first
    }
    func successor(to id: String, in list: [String]) -> String? {
        guard let index = list.firstIndex(of: id), list.count > 1 else { return nil }
        return list[index + 1 < list.count ? index + 1 : index - 1]
    }
    mutating func reconcile(previous: [String], current: [String]) {
        if let focusedID, current.contains(focusedID) { return }
        if let old = focusedID, let index = previous.firstIndex(of: old) {
            let remaining = Set(current)
            focusedID = previous.dropFirst(index + 1).first(where: remaining.contains)
                ?? previous.prefix(index).reversed().first(where: remaining.contains)
                ?? current.first
        } else { focusedID = current.first }
    }
}

/// A single-line AppKit editor so R, Escape and modified Return target the
/// actual field editor in the current window, including in a split view.
struct InboxReplyField: NSViewRepresentable {
    @Binding var text: String
    let store: ChatStore
    let channelID: String
    var rootID: String? = nil
    var posts: [MMPost] = []
    let placeholder: String
    let focusRequest: Int?
    let onBegin: () -> Void
    let onEnd: () -> Void
    let escape: () -> Void
    let editLast: () -> Void
    let submit: (Bool) -> Void

    private final class ReplyCell: NSTextFieldCell {
        lazy var editor: ReplyEditor = {
            let editor = ReplyEditor()
            editor.isFieldEditor = true
            return editor
        }()

        override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
    }

    private final class ReplyEditor: CompletingTextView {
        private var endingEditing = false

        override func resignFirstResponder() -> Bool {
            endingEditing = true
            defer { endingEditing = false }
            return super.resignFirstResponder()
        }

        override func checkText(in range: NSRange, types: NSTextCheckingTypes, options: [NSSpellChecker.OptionKey: Any] = [:]) {
            // A field editor normally flushes pending checks synchronously on
            // blur, including the system data scanner. This plain-text draft
            // only displays checking results while its editor is active.
            guard !endingEditing else { return }
            super.checkText(in: range, types: types, options: options)
        }
    }

    final class Field: NSTextField {
        var submit: ((Bool) -> Void)?
        var focusRequest: Int?
        private var handledRequest: Int?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            focusWhenAttached()
        }

        func focusWhenAttached() {
            guard let focusRequest, focusRequest != handledRequest, let window else { return }
            Task { @MainActor [weak self, weak window] in
                guard let self, let window, self.window === window, self.focusRequest == focusRequest,
                      self.handledRequest != focusRequest else { return }
                if self.currentEditor() === window.firstResponder || window.makeFirstResponder(self) {
                    self.handledRequest = focusRequest
                }
            }
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if event.modifierFlags.contains(.command), [36, 76].contains(event.keyCode),
               let editor = currentEditor(), window?.firstResponder === editor {
                submit?(true)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InboxReplyField
        init(_ parent: InboxReplyField) { self.parent = parent }

        func controlTextDidBeginEditing(_ notification: Notification) { parent.onBegin() }
        func controlTextDidEndEditing(_ notification: Notification) { parent.onEnd() }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.text = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.moveUp(_:)) where textView.string.isEmpty:
                parent.editLast()
                return true
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.text = textView.string
                // The field handles Command-Return using the actual key event.
                // A newline from the editor always leaves the conversation unread.
                parent.submit(false)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                control.window?.makeFirstResponder(nil)
                parent.escape()
                return true
            default: return false
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.cell = ReplyCell(textCell: "")
        field.isEditable = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }
    func updateNSView(_ field: Field, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        (field.cell as? ReplyCell)?.editor.configureCompletion(store: store, channelID: channelID, rootID: rootID, posts: posts)
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        field.submit = submit
        if field.stringValue != text { field.stringValue = text }
        field.focusRequest = focusRequest
        field.focusWhenAttached()
    }
}

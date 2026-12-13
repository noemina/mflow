import SwiftUI

struct PickerChoice: Identifiable {
    let id: String
    let title: String
    var detail = ""
    var aliases = ""
    var symbol: String?
    var enabled = true

    static func matching(_ query: String, in choices: [Self]) -> [Self] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return choices }
        return choices.filter { choice in
            let text = [choice.title, choice.detail, choice.aliases].joined(separator: " ")
            return terms.allSatisfy { text.localizedStandardContains($0) }
        }
    }
}

struct SearchPicker: View {
    let label: String
    let prompt: String
    let value: String
    let selection: String?
    var prepare: (() async -> Void)?
    let choices: () -> [PickerChoice]
    let pick: (String) -> Void
    @State private var presented = false

    var body: some View {
        Button { presented = true } label: {
            HStack(spacing: 6) {
                Text(verbatim: label + ": " + value).lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel(label)
        .accessibilityValue(value)
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            SearchChoiceList(prompt: prompt, choices: choices(), selected: Set([selection].compactMap { $0 })) { id in
                pick(id)
                presented = false
            }
            .task { await prepare?() }
        }
    }
}

struct SearchChoiceList: View {
    let prompt: String
    let choices: [PickerChoice]
    let selected: Set<String>
    let pick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var highlight: String?
    @State private var hovered: String?

    var body: some View {
        let matches = PickerChoice.matching(query, in: choices)
        let enabled = matches.filter(\.enabled).map(\.id)
        let current = highlight.flatMap { enabled.contains($0) ? $0 : nil }
            ?? (query.isEmpty ? enabled.first(where: selected.contains) : nil) ?? enabled.first
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                ChoiceSearchField(prompt: prompt, text: $query, move: { delta in
                    guard let current, let index = enabled.firstIndex(of: current) else { return }
                    hovered = nil
                    highlight = enabled[min(max(index + delta, 0), enabled.count - 1)]
                }, submit: {
                    if let current { pick(current) }
                }, cancel: { dismiss() })
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 9))
            .padding(8)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(matches) { item in
                            Button { pick(item.id) } label: {
                                HStack(spacing: 8) {
                                    if let icon = item.symbol {
                                        Image(systemName: icon).frame(width: 16).foregroundStyle(.secondary)
                                    }
                                    Text(verbatim: item.title).lineLimit(1)
                                    Spacer(minLength: 0)
                                    if !item.detail.isEmpty {
                                        Text(verbatim: item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Image(systemName: "checkmark").font(.caption.bold())
                                        .opacity(selected.contains(item.id) ? 1 : 0)
                                }
                                .padding(.horizontal, 9).frame(height: 30)
                                .background((hovered ?? current) == item.id ? Color.accentColor.opacity(0.16) : .clear,
                                            in: RoundedRectangle(cornerRadius: 7))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).disabled(!item.enabled)
                            .accessibilityAddTraits(selected.contains(item.id) ? .isSelected : [])
                            .onHover { inside in
                                if inside && item.enabled { hovered = item.id }
                                else if hovered == item.id { hovered = nil }
                            }
                        }
                    }.padding(.horizontal, 6)
                }
                .overlay {
                    if matches.isEmpty { Text("No matches").foregroundStyle(.secondary) }
                }
                .onChange(of: current, initial: true) {
                    if let current { proxy.scrollTo(current) }
                }
            }
            .frame(height: min(310, max(62, CGFloat(choices.count) * 31)))
            .padding(.bottom, 6)
        }
        .controlSize(.regular).font(.body).frame(width: 330)
        .onChange(of: query) { highlight = nil; hovered = nil }
    }
}

// Handle navigation in the field editor so Return never triggers the enclosing sheet's Send button.
private struct ChoiceSearchField: NSViewRepresentable {
    let prompt: String
    @Binding var text: String
    let move: (Int) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var owner: ChoiceSearchField
        init(_ owner: ChoiceSearchField) { self.owner = owner }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { owner.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.moveDown(_:)): owner.move(1)
            case #selector(NSResponder.moveUp(_:)): owner.move(-1)
            case #selector(NSResponder.insertNewline(_:)): owner.submit()
            case #selector(NSResponder.cancelOperation(_:)): owner.cancel()
            default: return false
            }
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
        field.delegate = context.coordinator
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.owner = self
        if field.stringValue != text { field.stringValue = text }
    }
}

struct ThreadPicker: View {
    let threads: [TransferThread]
    @Binding var selection: String?

    var body: some View {
        SearchPicker(label: "Thread", prompt: "Find a thread",
                     value: threads.first { $0.id == selection }?.title ?? "New message",
                     selection: selection ?? "", choices: {
            [PickerChoice(id: "", title: "New message", symbol: "square.and.pencil")] +
                threads.map { PickerChoice(id: $0.id, title: $0.title, symbol: "bubble.left.and.bubble.right") }
        }) { selection = $0.isEmpty ? nil : $0 }
    }
}

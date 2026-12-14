import AppKit
import MFlowCore
import SwiftUI

/// The text being completed is bounded on both sides of the insertion point.
struct ComposerToken: Equatable {
    let trigger: Character
    let query: String
    let range: NSRange
    let closedShortcode: Bool

    init?(_ text: String, selection: NSRange) {
        guard selection.length == 0, let caret = Range(selection, in: text)?.lowerBound else { return nil }
        func nameCharacter(_ c: Character) -> Bool { c.isLetter || c.isNumber || "_-.+".contains(c) }
        let prefix = text[..<caret]
        let closed = prefix.last == ":" && prefix.dropLast().last.map(nameCharacter) == true
        let queryEnd = closed ? text.index(before: caret) : caret
        let fragment = text[..<queryEnd].reversed().prefix(while: nameCharacter)
        let start = text.index(queryEnd, offsetBy: -fragment.count)
        guard start > text.startIndex else { return nil }
        let symbol = text.index(before: start)
        let trigger = text[symbol]
        guard "@~#:".contains(trigger), !closed || trigger == ":" else { return nil }
        let preceding = text[..<symbol]
        if let last = preceding.last, !last.isWhitespace && !"([{\"'“‘>*".contains(last) { return nil }
        guard !preceding.hasSuffix("]("), !Self.inCode(preceding) else { return nil }
        let query = String(text[start..<queryEnd])
        func valid(_ c: Character) -> Bool {
            nameCharacter(c) && (c != "." || trigger == "@") && (c != "+" || trigger == ":")
        }
        guard query.allSatisfy(valid) else { return nil }

        var end = caret
        if !closed {
            while end < text.endIndex, valid(text[end]) { end = text.index(after: end) }
            // Preserve a sentence-ending full stop when replacing an existing handle.
            while end > caret, text[text.index(before: end)] == "." { end = text.index(before: end) }
            if trigger == ":", end < text.endIndex, text[end] == ":" { end = text.index(after: end) }
        }
        self.trigger = trigger
        self.query = query
        self.range = NSRange(symbol..<end, in: text)
        closedShortcode = closed
    }

    // Wait for a boundary so :D can still grow into :Dancer: or a custom shortcode.
    private static let smileys = [
        ":D": "😁", ":-D": "😁", ":)": "🙂", ":-)": "🙂", ";)": "😉", ";-)": "😉",
        ":P": "😛", ":-P": "😛", ":(": "🙁", ":-(": "🙁", ":'(": "😢", ":’(": "😢",
        ":O": "😮", ":-O": "😮", "<3": "❤️"
    ]

    static func smiley(atEndOf text: Substring) -> (emoji: String, range: NSRange)? {
        for length in [2, 3] {
            let suffix = text.suffix(length)
            guard let emoji = smileys[String(suffix)] else { continue }
            let before = text[..<suffix.startIndex]
            guard before.last?.isWhitespace ?? true, !inCode(before) else { continue }
            return (emoji, NSRange(suffix.startIndex..<text.endIndex, in: text.base))
        }
        return nil
    }

    static func finishingSmiley(in text: String) -> String {
        guard let match = smiley(atEndOf: text[...]) else { return text }
        return (text as NSString).replacingCharacters(in: match.range, with: match.emoji)
    }

    private static func inCode(_ prefix: Substring) -> Bool {
        guard prefix.contains("`") || prefix.contains("~~~") else { return false }
        var fence: (Character, Int)?
        var inlineTicks = 0
        for line in prefix.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop(while: { $0 == " " })
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let run = trimmed.prefix(while: { $0 == marker }).count
                if run >= 3 {
                    if fence == nil { fence = (marker, run) }
                    else if let (open, count) = fence, marker == open, run >= count { fence = nil }
                    inlineTicks = 0
                    continue
                }
            }
            guard fence == nil else { continue }
            var index = line.startIndex
            while index < line.endIndex {
                let next = line.index(after: index)
                if line[index] == "\\" { index = next < line.endIndex ? line.index(after: next) : next }
                else if line[index] == "`" {
                    let ticks = line[index...].prefix(while: { $0 == "`" })
                    if inlineTicks == 0 { inlineTicks = ticks.count }
                    else if inlineTicks == ticks.count { inlineTicks = 0 }
                    index = ticks.endIndex
                } else { index = next }
            }
        }
        return fence != nil || inlineTicks != 0
    }

    func insertion(of value: String, into text: String) -> (String, NSRange)? {
        guard let original = Range(range, in: text) else { return nil }
        let end = original.upperBound
        let token = trigger == ":" ? EmojiSearch.insertion(for: value) : String(trigger) + value
        if end == text.endIndex { return (token + " ", range) }
        if text[end] == " " {
            return (token + " ", NSRange(original.lowerBound..<text.index(after: end), in: text))
        }
        return (token, range)
    }
}

/// Context is local to the editor, including when a popout and the main window differ.
struct MentionRanking {
    let me: String
    private var priority: [String: Int] = [:]

    init(me: String, partner: String?, channelID: String, rootID: String?, posts: [MMPost], recentDMs: [String]) {
        self.me = me
        for (index, id) in recentDMs.enumerated() { priority[id] = 500 + index }
        // Newer speakers win within each group. Keep the root even in long threads.
        func consider(_ post: MMPost, index: Int) {
            guard post.channelID == channelID, !post.isDeleted, !post.type.hasPrefix("system_") else { return }
            let rank: Int
            if post.id == rootID { rank = 1 }
            else if post.rootID == rootID { rank = 2 + index }
            else { rank = 200 + index }
            priority[post.userID] = min(priority[post.userID] ?? .max, rank)
        }
        if let first = posts.first, first.id == rootID { consider(first, index: 0) }
        for (index, post) in posts.reversed().prefix(150).enumerated() { consider(post, index: index) }
        if let partner { priority[partner] = 0 }
    }

    func suggestions(_ users: [String: MMUser], query: String, members: [MMUser] = []) -> [MMUser] {
        var candidates = users
        var ranks = priority
        for member in members {
            candidates[member.id] = member
            ranks[member.id] = min(ranks[member.id] ?? .max, 400)
        }
        func normalized(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        let term = normalized(query)
        typealias Key = (Int, Int, Int, String)
        var best: [(key: Key, user: MMUser)] = []
        for user in candidates.values {
            let handle = user.username.lowercased()
            let match: Int
            if !term.isEmpty && handle == term { match = 0 }
            else if term.isEmpty || handle.hasPrefix(term) { match = 1 }
            else {
                let name = normalized(user.displayName + " " + (user.nickname ?? ""))
                if name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(term) }) {
                    match = 1
                } else if handle.contains(term) || name.contains(term) { match = 2 }
                else { continue }
            }
            let rank = ranks[user.id] ?? .max
            let penalty = user.id == me ? 2 : (user.isBot == true && rank != 0 ? 1 : 0)
            let key: Key = (match, penalty, rank, handle)
            // Only the first seven rows can be displayed.
            let index = best.firstIndex { key < $0.key } ?? best.count
            if index < 7 {
                best.insert((key, user), at: index)
                if best.count > 7 { best.removeLast() }
            }
        }
        return best.map(\.user)
    }
}

private struct ComposerMatch: Identifiable, Equatable {
    let id: String
    let value: String
    let title: String
    let symbol: String?

    init(_ user: MMUser) {
        id = user.id; value = user.username; title = user.displayName; symbol = "person"
    }
    init(_ channel: MMChannel, teamCount: Int = 1) {
        id = channel.name; value = channel.name
        title = teamCount > 1 ? String(localized: "\(teamCount) teams") : channel.workspaceTitle
        symbol = teamCount > 1 ? "number" : channel.channelSymbol
    }
    init(emoji name: String) {
        id = name; value = name; title = name; symbol = nil
    }
}

private struct CompletionList: View {
    static let rowHeight: CGFloat = 28
    static let inset: CGFloat = 5

    let matches: [ComposerMatch]
    let selected: Int
    let trigger: Character
    let emoji: EmojiStore?
    let choose: (ComposerMatch) -> Void
    @State private var hovered: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(matches.enumerated()), id: \.element.id) { index, match in
                Button { choose(match) } label: {
                    HStack(spacing: 8) {
                        if let symbol = match.symbol {
                            Image(systemName: symbol).frame(width: 18).foregroundStyle(.secondary)
                        } else {
                            EmojiGlyph(name: match.value, size: 18, store: emoji).frame(width: 18)
                        }
                        Text(verbatim: trigger == ":" ? ":\(match.value):" : String(trigger) + match.value).fontWeight(.medium)
                        if match.title != match.value {
                            Text(verbatim: match.title).foregroundStyle(.secondary).layoutPriority(-1)
                        }
                        Spacer(minLength: 0)
                    }
                    .lineLimit(1).padding(.horizontal, 8).frame(height: Self.rowHeight)
                    .background(index == selected || hovered == match.id ? Color.accentColor.opacity(0.16) : .clear,
                                in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(index == selected ? .isSelected : [])
                    .onHover { inside in
                        if inside { hovered = match.id } else if hovered == match.id { hovered = nil }
                    }
            }
        }
        .padding(Self.inset).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.separator, lineWidth: 1).allowsHitTesting(false) }
    }
}

private final class CompletionPanel: NSPanel {
    var matches: [ComposerMatch] = []
    var choose: ((ComposerMatch) -> Void)?
    private var pressedID: String?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // A field editor must remain first responder in its own window throughout the click.
    // Process pointer clicks in the panel; the SwiftUI buttons still handle accessibility presses.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            pressedID = match(at: event.locationInWindow)?.id
        case .leftMouseDragged:
            break
        case .leftMouseUp:
            let pressed = pressedID
            pressedID = nil
            if let match = match(at: event.locationInWindow), match.id == pressed { choose?(match) }
        default:
            super.sendEvent(event)
        }
    }

    private func match(at pointInWindow: CGPoint) -> ComposerMatch? {
        guard let contentView else { return nil }
        let point = contentView.convert(pointInWindow, from: nil)
        let rows = contentView.bounds.insetBy(dx: CompletionList.inset, dy: CompletionList.inset)
        guard rows.contains(point) else { return nil }
        let offset = contentView.isFlipped ? point.y - rows.minY : rows.maxY - point.y
        let index = Int(offset / CompletionList.rowHeight)
        return matches.indices.contains(index) ? matches[index] : nil
    }
}

/// Both composer controls keep first responder while their nonactivating suggestion panel is open.
class CompletingTextView: NSTextView {
    private weak var store: ChatStore?
    private var channelID: String?
    private var rootID: String?
    private var mentionPosts: [MMPost] = []
    private var token: ComposerToken?
    private var matches: [ComposerMatch] = []
    private var navigated = false
    private var selected = 0
    private var search: Task<Void, Never>?
    private var panel: CompletionPanel?

    func configureCompletion(store: ChatStore, channelID: String, rootID: String?, posts: [MMPost]) {
        mentionPosts = posts
        if self.store !== store || self.channelID != channelID || self.rootID != rootID {
            self.rootID = rootID
            resetCompletion()
            self.store = store
            self.channelID = channelID
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSTextView.didChangeSelectionNotification, object: self)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        resetCompletion()
        if let window {
            center.addObserver(self, selector: #selector(selectionChanged(_:)), name: NSTextView.didChangeSelectionNotification, object: self)
            center.addObserver(self, selector: #selector(windowResignedKey(_:)), name: NSWindow.didResignKeyNotification, object: window)
        }
    }

    @objc private func selectionChanged(_ note: Notification) { updateCompletion() }
    @objc private func windowResignedKey(_ note: Notification) { resetCompletion() }
    override func didChangeText() { super.didChangeText(); updateCompletion() }
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { resetCompletion() }
        return resigned
    }

    override func insertText(_ value: Any, replacementRange: NSRange) {
        let range = replacementRange.location == NSNotFound ? selectedRange() : replacementRange
        if !hasMarkedText(), range.length == 0, let input = value as? String,
           input.count == 1, let character = input.first, character.isWhitespace || ".,!?;".contains(character),
           let caret = Range(range, in: string)?.lowerBound,
           let match = ComposerToken.smiley(atEndOf: string[..<caret]) {
            super.insertText(match.emoji + input, replacementRange: match.range)
        } else {
            super.insertText(value, replacementRange: replacementRange)
        }
    }

    override func keyDown(with event: NSEvent) {
        if panel != nil, !hasMarkedText(), event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) {
            switch event.keyCode {
            case 53: closePanel(); return // Escape leaves the token as typed.
            case 125, 126:
                navigated = true
                selected = (selected + (event.keyCode == 125 ? 1 : matches.count - 1)) % matches.count
                showPanel()
                return
            case 36, 76:
                if token?.closedShortcode == true {
                    // The user already finished typing this shortcode. Return sends the draft normally.
                    resetCompletion()
                } else { choose(matches[selected]); return }
            case 48: choose(matches[selected]); return // Tab
            default: break
            }
        }
        handleEditingKey(event)
    }

    func handleEditingKey(_ event: NSEvent) { super.keyDown(with: event) }

    private func updateCompletion() {
        guard window?.firstResponder === self, !hasMarkedText(), selectedRanges.count == 1,
              let next = ComposerToken(string, selection: selectedRange()),
              let store, let channelID else { resetCompletion(); return }
        guard token != next else { return }
        search?.cancel()
        navigated = false
        token = next
        if next.trigger == "@" {
            let users = store.users.merging(store.inbox.authors) { first, _ in first }
            let me = store.user?.id ?? ""
            let ranking = MentionRanking(me: me, partner: store.channel(withID: channelID)?.directPartnerID(for: me),
                                         channelID: channelID, rootID: rootID,
                                         posts: mentionPosts.isEmpty ? (store.openingTimeline(in: channelID) ?? []) : mentionPosts,
                                         recentDMs: store.sidebarDirect.prefix(30).compactMap { $0.directPartnerID(for: me) })
            setMatches(ranking.suggestions(users, query: next.query).map(ComposerMatch.init), preserveSelection: false)
            guard !next.query.isEmpty, !store.isOffline, let client = store.client else { return }
            search = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(180))
                    let results = try await client.searchPeople(next.query, channelID: channelID)
                    try Task.checkCancellation()
                    guard let self, self.token == next, self.store?.client === client else { return }
                    let ranked = ranking.suggestions(users, query: next.query, members: results)
                    self.setMatches(ranked.map(ComposerMatch.init), preserveSelection: self.navigated)
                } catch {}
            }
        } else if next.trigger == ":" {
            // Return should send a complete smiley, not accept an unrelated shortcode.
            if next.range.location + next.range.length == selectedRange().location,
               let caret = Range(selectedRange(), in: string)?.lowerBound,
               ComposerToken.smiley(atEndOf: string[..<caret]) != nil {
                closePanel()
                return
            }
            let emoji = store.emoji
            updateEmojiMatches(for: next, from: emoji)
            if emoji.catalog == nil {
                search = Task { [weak self] in
                    await emoji.waitForCatalog()
                    guard !Task.isCancelled, let self, self.token == next else { return }
                    self.updateEmojiMatches(for: next, from: emoji)
                }
            }
        } else {
            let team = store.channel(withID: channelID)?.teamID ?? ""
            let channels = store.sidebarChannels.filter { team.isEmpty || $0.teamID == team }
            let groups = Dictionary(grouping: channels, by: \.name)
            let suggestions = groups.values.compactMap { group in
                group.first.map { ComposerMatch($0, teamCount: group.count) }
            }
            updateMatches(suggestions, for: next)
        }
    }

    private func updateEmojiMatches(for token: ComposerToken, from emoji: EmojiStore) {
        let names = emoji.searchIndex.matches(token.query, exact: token.closedShortcode)
        setMatches(names.prefix(7).map { ComposerMatch(emoji: $0) })
    }

    private func updateMatches(_ candidates: [ComposerMatch], for token: ComposerToken) {
        let query = token.query.lowercased()
        var unique = Set<String>()
        let filtered = candidates.filter { match in
            unique.insert(match.id).inserted && (query.isEmpty || match.value.localizedCaseInsensitiveContains(query)
                                                  || match.title.localizedCaseInsensitiveContains(query))
        }
        let ranked = filtered.sorted { left, right in
            let lhs = left.value.lowercased(), rhs = right.value.lowercased()
            if lhs.hasPrefix(query) != rhs.hasPrefix(query) { return lhs.hasPrefix(query) }
            return lhs < rhs
        }
        setMatches(Array(ranked.prefix(7)))
    }

    private func setMatches(_ next: [ComposerMatch], preserveSelection: Bool = true) {
        let prior = preserveSelection && matches.indices.contains(selected) ? matches[selected] : nil
        matches = next
        if navigated, token?.trigger == "@", let prior, !matches.contains(where: { $0.id == prior.id }) {
            matches.insert(prior, at: min(selected, matches.count))
            if matches.count > 7 { matches.removeLast() }
        }
        selected = matches.firstIndex { $0.id == prior?.id } ?? 0
        if matches.isEmpty { closePanel() } else { showPanel() }
    }

    private func choose(_ match: ComposerMatch) {
        guard let token, token == ComposerToken(string, selection: selectedRange()),
              let (replacement, range) = token.insertion(of: match.value, into: string) else { resetCompletion(); return }
        resetCompletion()
        insertText(replacement, replacementRange: range)
        // With adjacent punctuation the caret still touches the completed token.
        // Suppress it until the user edits or moves to a different token.
        closePanel()
        self.token = ComposerToken(string, selection: selectedRange())
    }

    private func resetCompletion() {
        token = nil
        closePanel()
    }

    private func closePanel() {
        search?.cancel()
        search = nil
        matches = []
        selected = 0
        if let panel { panel.parent?.removeChildWindow(panel); panel.orderOut(nil); self.panel = nil }
    }

    private func showPanel() {
        guard let token, let window, let screen = window.screen, !matches.isEmpty else { return }
        let popup = panel ?? CompletionPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                             backing: .buffered, defer: false)
        let choose: (ComposerMatch) -> Void = { [weak self] in self?.choose($0) }
        popup.matches = matches
        popup.choose = choose
        let list = CompletionList(matches: matches, selected: selected, trigger: token.trigger, emoji: store?.emoji, choose: choose)
        if let host = popup.contentView as? NSHostingView<CompletionList> { host.rootView = list }
        else {
            popup.contentView = NSHostingView(rootView: list)
            popup.isOpaque = false
            popup.backgroundColor = .clear
            popup.hasShadow = true
            popup.becomesKeyOnlyIfNeeded = true
            popup.animationBehavior = .none
            popup.isReleasedWhenClosed = false
        }
        let label = switch token.trigger {
        case "@": "Suggested people"
        case ":": "Suggested emoji"
        default: "Suggested channels"
        }
        popup.setAccessibilityLabel(label)
        let caret = firstRect(forCharacterRange: NSRange(location: token.range.location, length: 0), actualRange: nil)
        let available = screen.visibleFrame
        let width = min(300, available.width)
        let height = CGFloat(matches.count) * CompletionList.rowHeight + 2 * CompletionList.inset
        let x = max(available.minX, min(caret.minX, available.maxX - width))
        let y = caret.maxY + 5 + height <= available.maxY ? caret.maxY + 5 : max(available.minY, caret.minY - height - 5)
        popup.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        if panel == nil {
            panel = popup
            window.addChildWindow(popup, ordered: .above)
            popup.orderFront(nil)
        }
    }
}

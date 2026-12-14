import SwiftUI

struct UnreadBadge: View {
    enum Kind {
        case mention, message, reply

        var symbol: String {
            switch self {
            case .mention: "at"
            case .message: "bubble.left"
            case .reply: "bubble.left.and.bubble.right"
            }
        }
    }

    private let kind: Kind
    private let count: Int
    private let subdued: Bool
    private let compact: Bool
    @Environment(\.colorScheme) private var scheme

    init(_ kind: Kind, count: Int, compact: Bool = false, subdued: Bool = false) {
        self.subdued = subdued
        self.kind = kind
        self.count = count
        self.compact = compact
    }

    private var description: Text {
        switch kind {
        case .mention: Text("^[\(count) unread mention](inflect: true)")
        case .message: Text("^[\(count) unread message](inflect: true)")
        case .reply: Text("^[\(count) unread reply](inflect: true)")
        }
    }

    var body: some View {
        let tint: Color = kind == .mention ? .orange : .accentColor
        let ink: Color = kind == .mention || scheme == .dark ? .black : .white
        HStack(spacing: compact ? 2 : 3) {
            Image(systemName: kind.symbol).imageScale(compact ? .small : .medium)
            Text(count, format: .number).monospacedDigit()
        }
        .font(.caption2.weight(compact ? .semibold : .bold))
        .foregroundStyle(subdued ? Color.secondary : ink)
        .padding(.horizontal, compact ? 4 : 6).padding(.vertical, compact ? 0 : 2)
        .background(subdued ? Color.secondary.opacity(0.14) : tint, in: Capsule())
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description)
        .help(description)
    }
}

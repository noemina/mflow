import MFlowCore
import SwiftUI

extension MMPost {
    func groups(with previous: MMPost?, calendar: Calendar = .current) -> Bool {
        guard let previous, !userID.isEmpty, previous.userID == userID,
              type.isEmpty, previous.type.isEmpty, channelID == previous.channelID,
              rootID == previous.rootID else { return false }
        return calendar.isDate(createdAt, inSameDayAs: previous.createdAt)
    }

    var isMembershipNotice: Bool {
        guard !type.isEmpty else { return false }
        return switch type {
        case "system_join_channel", "system_leave_channel", "system_join_team", "system_leave_team",
             "system_add_to_channel", "system_remove_from_channel", "system_add_to_team", "system_remove_from_team",
             "system_guest_join_channel", "system_add_guest_to_chan", "system_join_leave", "system_add_remove":
            true
        default:
            false
        }
    }
}

/// Indexes refer to the same immutable array of posts used to draw the transcript.
struct ChannelTimelineRow: Identifiable {
    enum Content {
        case message
        case membership(ArraySlice<MMPost>, expanded: Bool)
        case membershipDetail
    }

    let id: String
    let index: Int
    let content: Content

    static func rows(in posts: [MMPost], firstUnreadID: String?, expandedIDs: Set<String>,
                     revealing targetID: String? = nil, calendar: Calendar = .current) -> [Self] {
        var result: [Self] = []
        result.reserveCapacity(posts.count)
        var index = 0
        while index < posts.count {
            let first = posts[index]
            guard first.isMembershipNotice else {
                result.append(Self(id: first.id, index: index, content: .message))
                index += 1
                continue
            }
            var end = index + 1
            while end < posts.count, posts[end].isMembershipNotice, posts[end].id != firstUnreadID,
                  calendar.isDate(first.createdAt, inSameDayAs: posts[end].createdAt) {
                end += 1
            }
            let range = index..<end
            let expanded = range.contains { expandedIDs.contains(posts[$0].id) || posts[$0].id == targetID }
            // The disclosure keeps the first post's scroll target, including its day and unread dividers.
            result.append(Self(id: first.id, index: index, content: .membership(posts[range], expanded: expanded)))
            if expanded {
                for detail in range.dropFirst() {
                    result.append(Self(id: posts[detail].id, index: detail, content: .membershipDetail))
                }
            }
            index = end
        }
        return result
    }
}

struct TimelinePostContent<Content: View>: View {
    let row: ChannelTimelineRow
    @Binding var expandedIDs: Set<String>
    @ViewBuilder let message: () -> Content

    @ViewBuilder
    var body: some View {
        switch row.content {
        case .message:
            message()
        case let .membership(notices, expanded):
            VStack(alignment: .leading, spacing: 0) {
                disclosure(notices, expanded: expanded)
                if expanded { detail }
            }
        case .membershipDetail:
            detail
        }
    }

    private var detail: some View {
        message().padding(.leading, 6)
            .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2) }
            .padding(.leading, 24)
    }

    private func disclosure(_ notices: ArraySlice<MMPost>, expanded: Bool) -> some View {
        Button {
            if expanded { expandedIDs.subtract(notices.map(\.id)) }
            else { expandedIDs.insert(row.id) }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "person.2").frame(width: 30)
                Text("^[\(notices.count) membership change](inflect: true)")
                Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2)
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 5).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
    }
}

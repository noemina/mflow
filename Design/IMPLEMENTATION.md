# MFlow redesign: implementation brief

This document is for the agent that implements the redesign. It describes what to build, in what order, and how to tell when each part is done. The mockups in `Design/screens/` are the visual reference; this text is the behavioural reference. Where the two disagree, this text wins.

The current policy for attachment downloads, presentation, retention, and Quick Look is in [Attachment previews and local storage](attachment-policy.md).

## What you are building

MFlow is a native SwiftUI client for CERN Mattermost (see the top-level `README.md`). Today it signs in, lists channels, shows one conversation as plain text, sends text, and polls every four seconds. The redesign keeps Mattermost's feature set and adds three things the owner cares about most:

1. **One Inbox** that shows every unread message the user actually wants to read, across direct messages, followed channels, followed threads and mentions.
2. **Very good attachment handling**, especially PDFs. A single-page PDF is almost always a plot and is drawn inline. Everything else opens with the system Quick Look panel (Space) or in Preview (double-click). There is no PDF reader inside MFlow.
3. **A native macOS look and feel** in the Liquid Glass design language, plus system integrations a web client cannot offer.

## Files in this folder

| Path | What it is |
|---|---|
| `screens/N-name.png` | Rendered mockups at 2x. Look at these first. |
| `screens/N-name.html` | The same mockups as static HTML. Open in a browser to inspect exact spacing, sizes and colours. |
| `canvas/*.dc.html`, `canvas/canvas.json` | Source of the design canvas. Only needed to revise the mockups; do not parse these to implement. |

| # | Screen | Shows |
|---|---|---|
| 1 | `1-inbox` | The Inbox: unread items grouped by conversation, inline reply, triage keys |
| 2 | `2-channel` | A channel: inline plots, multi-page PDF card, thread inspector, composer with staged attachments |
| 3 | `3-quick-look` | What Space and double-click do on an attachment |
| 4 | `4-files` | Attachment library with plot gallery and search inside PDFs |
| 5 | `5-follow-levels` | The four per-channel follow levels and the Inbox settings pane |
| 6 | `6-jump-palette` | The ⌘K palette |
| 7 | `7-system-integration` | Menu bar, notifications, command-line tool, share sheet, pinned plots, offline |

All names, channels and messages in the mockups are invented placeholder content.

## Ground rules

- **Use system components before drawing anything.** The mockups imitate Liquid Glass in HTML. Do not reproduce their CSS (blur values, shadows, gradients). Build with `NavigationSplitView`, `.toolbar`, `.inspector`, `.searchable`, `MenuBarExtra`, standard buttons and controls, compiled against the current SDK, and the system supplies the glass. Apply custom glass (`glassEffect`, `GlassEffectContainer`, `.buttonStyle(.glass)`) only to custom floating elements: the composer, the pinned-plot panel, the ⌘K palette. Check each API name against the installed SDK before using it; they are recalled from memory here.
- **The tinted backdrop in the mockups is not part of the design.** It stands in for the desktop showing through glass. Do not add gradient backgrounds.
- **Deployment target.** `project.yml` and `Package.swift` say macOS 14. Liquid Glass needs macOS 26 or later. Raise the target for the app (the owner asked for a macOS 27 look and builds with Xcode 27.2); `MFlowCore` can stay lower if that is free.
- **Light and dark.** Only light mode is drawn. Use semantic colours and materials so dark mode works without a second design. The accent is the teal of the app icon (`#0A7285` in the mockups); define it once as the app's accent colour.
- **Keep the existing structure.** `MFlowCore` (Swift package: API client, models, sign-in) stays free of UI. `Mac/` holds the app. Follow the code's current conventions: `@Observable` store on the main actor, `async` client methods, stale-result guards, tests for every store behaviour (`MacTests/ChatStoreTests.swift`, `Tests/MFlowCoreTests/`).
- **Verify the API before relying on it.** Endpoint and field names below are from memory of the Mattermost v4 API and need checking against the server source for the version CERN runs (the README links v11.7.16). One item is explicitly unconfirmed and marked so.
- **Security posture stays.** The client refuses redirects and never sends the token off-host. File downloads and the WebSocket must keep that property.
- `just test` must pass after every phase.

## Core concept: follow levels and the Inbox

### Follow levels

Every channel has one of four levels. They are stored in Mattermost's own per-channel notification settings (`notify_props` on the channel membership), so web and mobile clients agree with MFlow. Do not keep a separate local list.

| Level | Inbox receives | Sidebar | Banner | `notify_props` written |
|---|---|---|---|---|
| Follow everything | every message | under "Following", with unread count | only for mentions | `mark_unread=all`, `desktop=all`, `channel_auto_follow_threads=on` |
| Mentions and threads (default) | mentions, keywords, followed threads | bold name with a clickable unread badge that opens the channel’s messages and threads | for mentions | `mark_unread=all`, `desktop=mention` |
| Quiet | direct @mentions only | never bold | for direct mentions | `mark_unread=mention`, `desktop=mention`, `ignore_channel_mentions=on` |
| Muted | nothing | dimmed, at the bottom | never | `mark_unread=mention`, `desktop=none`, `push=none` |

Reading a level back: `desktop=all` means Follow everything; `desktop=none` means Muted; `mark_unread=mention` with `ignore_channel_mentions=on` means Quiet; anything else is Mentions and threads. `desktop=default` resolves through the user's global setting.

Unconfirmed: `channel_auto_follow_threads` is believed to exist as a per-channel key but was not verified. If it does not exist on the server, follow threads client-side for Follow-everything channels or drop the automatic thread following, and say which you did.

Direct and group messages are always in the Inbox and have no level.

### What the Inbox contains

An Inbox item is a conversation with unread content the user asked for:

- every direct or group message channel with unread posts,
- every Follow-everything channel with unread posts,
- every followed thread with unread replies (as its own item, titled by the root post),
- every post that mentions the user or matches a keyword, in any non-muted channel (as an item for that channel that shows only the mentioning posts and states how many other messages it is leaving out).

Channels at Mentions-and-threads level with unread non-mention posts are **not** in the Inbox. They are summarised in one dashed row at the bottom ("14 more channels have new messages…") with a "Skim them" action that lists them.

### Inbox behaviour (screen 1)

- Items are ordered direct messages first, then oldest unread first. The order is a setting.
- Each item shows its unread posts in full, oldest first, starting at the server's unread boundary. If there are more than 10, show the latest 3 and a "Show N earlier messages" control.
- Attachments render exactly as in the channel view, including inline plots.
- One item has keyboard focus (accent ring). The right-hand column lists the queue and the keys.
- Keys: `J`/`K` next/previous item, `E` mark read and advance, `R` focus the inline reply field, `U` keep unread, `H` remind in an hour, `→` open in its channel, `Space` Quick Look the focused attachment, `⇧⌘A` mark everything read.
- Inline reply: Return sends, `⌘Return` sends and marks read. A reply in a thread item posts into that thread.
- "Mark as read while I scroll past" is a setting, on by default. When off, nothing is marked read until `E`.
- Marking read calls the server so other clients agree. Channels: view the channel. Threads: mark the thread read. `U` sets the channel unread from the item's first unread post.
- Filter control in the toolbar: All, Direct, Followed channels, Threads, Mentions, each with its count.
- The Dock badge and menu bar count equal the number of unread posts in the Inbox, never the total across all channels.

### Sidebar (all screens)

Top to bottom: workspace name and compose button; "Jump to…" field that opens the ⌘K palette; fixed rows Inbox, Threads, Files, Drafts, Saved; section "Following" (Follow-everything channels, with counts); "Direct messages"; "Channels" (all other levels; a mention shows an orange count pill, otherwise bold-or-not only); footer with the user and connection state. Muted channels sort to the bottom, dimmed.

## Attachments

### Rules

| File | In the timeline | Space | Double-click |
|---|---|---|---|
| PDF, exactly 1 page | drawn inline as a plot, vector-sharp, with a caption bar (name, "PDF · 1 page", size) | Quick Look | open in Preview |
| PDF, more pages | card with name, page count, size and a strip of the first four page thumbnails | Quick Look | open in Preview |
| Image | inline | Quick Look | open in default app |
| Anything else (`.root`, archives, code) | compact row with type tag, name, size, download state, "Download" | Quick Look if a preview exists | open in default app |

- **Page count is not in Mattermost's file metadata.** Download the PDF and ask PDFKit (`PDFDocument.pageCount`). Download PDFs up to a size limit automatically (start with 20 MB; make it a constant) so the single-page decision is made before the row appears; above the limit show the document card with a download control and decide after download. Password-protected or unreadable PDFs fall back to the document card.
- **Rendering.** Draw the page with PDFKit at the display's scale into a cached image; redraw at the new size when the row is resized or zoomed. Respect the page's crop box. Constrain inline plots to a maximum width (about 500 pt in the mockup) and let several consecutive plots in one post sit side by side.
- **Quick Look** is the system panel (`QLPreviewPanel`, or SwiftUI's `quickLookPreview` with the item list). Feed it local file URLs for every attachment in the current conversation, in timeline order, so the arrow keys step through them without closing the panel. Space toggles it for the selected or hovered attachment, in the channel, the Inbox and Files.
- **Open in Preview** means `NSWorkspace.shared.open(fileURL)`, which uses the default app for the type.
- **Local files.** Keep downloads in the app's cache directory under `<file id>/<original file name>` so Quick Look, Preview and drag-and-drop show the real name. The app is sandboxed; confirm that files opened this way are readable by the receiving app and adjust the location if not.
- **Drag out.** Every attachment is draggable to Finder, Keynote and other apps as the original file. Plots additionally offer a PNG representation. `⌘C` on a selected plot copies it as an image.
- **Composer staging (screen 2).** Dropping a file anywhere in the window, pasting, or picking a file stages it above the text field as a chip with a thumbnail and a line stating how it will appear ("1 page · will show inline as a plot" or "12 pages · attaches as document"). Chips can be removed before sending. Upload on send, then create the post with the returned file ids.
- **Not in scope:** an in-app PDF reader, page-anchored comments, region annotations, version comparison. These were drawn in an earlier draft and removed at the owner's request.

### Files view (screen 4)

A library of all attachments across conversations. Filter chips by kind (Plots, Slides and documents, Images, Data and code), filters for sender, conversation and date, gallery and list layouts, a search field that also matches text inside PDFs, and an inspector for the selected file (preview, metadata, the message it came with, actions: Quick Look, Jump to message, Copy as PNG, Open in Preview, Forward). "Plots" means single-page PDFs and images.

Text search inside PDFs: use the server's file search if CERN's server has content extraction enabled; otherwise extract text locally with PDFKit when a file is downloaded and index it in the local store. Find out which applies before building.

## Other screens

### Channel (screen 2)

- Toolbar: channel name and header line; the follow-level control (shows the current level, opens the level picker of screen 5 as a popover; `⌥⌘1`…`⌥⌘4` set it directly); Files (the Files view scoped to this channel); Pinned; search in channel (`⌘F`).
- Timeline: day separators, a "New since you were last here" line at the unread boundary, grouped consecutive posts by the same author, Markdown, reactions, edited marks, and a "N replies" control under thread roots. Mattermost features not drawn (reactions, emoji, edit, delete, pin, save, mentions autocomplete, typing indicators) are expected at parity with the web client; add them in the standard macOS idiom.
- Thread: opens as a trailing inspector, with a Following toggle and its own reply field.
- Composer: floating glass bar at the bottom; multi-line; Return sends, Shift-Return inserts a line break.

### ⌘K palette (screen 6)

One field searching conversations, files, messages and commands, results in those sections. Operators as chips: `from:`, `in:`, `has:pdf`, `has:plot`, `before:`, and `>` for commands. Return opens, `⌘Return` opens in a new window, `⌥Return` opens beside the current conversation, Space previews a file result, Tab narrows to one section. Conversation and command matching is local and instant; message and file results come from server search and arrive after.

### Follow levels and settings (screen 5)

The level picker (four options with the consequences listed underneath) and a Settings pane: default level for newly joined channels, Inbox order, mark-read-on-scroll, collapse threshold, badge behaviour, keywords that count as mentions (the user's Mattermost mention keys), and per-Focus behaviour.

### System integration (screen 7)

- **Menu bar item** with the Inbox count and a popover listing the top items, a quick reply field and Mark read. Global shortcut to open it.
- **Notifications** with reply, mark-read and Quick Look actions, and the plot as the notification image when the post carries a single-page PDF or an image. Sent only for content that qualifies for the Inbox.
- **Focus filter** so each macOS Focus can restrict what notifies (everything in Inbox, direct messages only, or hide message text).
- **Share extension and Dock drop** to send a file from other apps: pick a conversation or thread, add a message, send.
- **Command-line tool** `mflow` (`mflow send <files> --to <channel> [--thread last] [-m text]`, `mflow inbox --count`) and matching Shortcuts actions, so a plotting script can post its output.
- **Pinned plots:** `⌥`-click a plot to float it in a small always-on-top panel. Conversations open in their own windows or tabs.
- **Local store and offline:** cached history and files, queued sends, session token in the Keychain (today the session is memory-only and lost on quit), Spotlight indexing, WebSocket instead of polling, `mflow://` links to a message or thread.

## Mattermost API notes

Verify each of these against the server version before use.

| Need | Endpoint or event |
|---|---|
| Memberships with unread state and `notify_props` | `GET /users/{user}/teams/{team}/channels/members` (per team); each has `msg_count`, `mention_count`, `last_viewed_at`, `notify_props`. Unread count is the channel's `total_msg_count` minus the member's `msg_count`. With collapsed threads on, the `_root` variants of those counters apply. |
| Posts around the unread boundary | `GET /users/{user}/channels/{channel}/posts/unread?limit_before=&limit_after=` |
| Mark channel read | `POST /channels/members/{user}/view` with `channel_id` |
| Mark unread from a post | `POST /users/{user}/posts/{post}/set_unread` |
| Change a follow level | `PUT /channels/{channel}/members/{user}/notify_props` |
| Followed threads | `GET /users/{user}/teams/{team}/threads?unread=true&extended=true`; read with `PUT …/threads/{thread}/read/{timestamp}`; follow with `PUT`/`DELETE …/threads/{thread}/following` |
| Thread contents | `GET /posts/{post}/thread` |
| File metadata | posts carry `file_ids` and `metadata.files` (id, name, extension, size, mime type, image dimensions) |
| File bytes | `GET /files/{file}`, `/files/{file}/thumbnail`, `/files/{file}/preview` |
| Upload | `POST /files` (multipart, `channel_id`), then `POST /posts` with `file_ids` |
| Search | `POST /teams/{team}/posts/search`, `POST /teams/{team}/files/search` |
| Live updates | WebSocket at `/api/v4/websocket`, authenticated with the session token. Handle at least `posted`, `post_edited`, `post_deleted`, `channel_viewed`, `thread_updated`, `thread_read_changed`, `channel_member_updated`, `typing`, and reconnect with a resync of memberships. |

The current client only accepts alphanumeric path components and JSON bodies (`MattermostClient.request`). File download, multipart upload and query-only endpoints need new, equally strict request builders rather than loosening that check.

## Suggested order

Each phase should leave the app shippable.

1. **Foundations.** Persist the session in the Keychain. Add a local store for channels, memberships, posts, users and files. Replace polling with the WebSocket, keeping a slow poll as a fallback. Extend the models (`MMPost` needs root id, reply count, file metadata, edit time, props; memberships need counts and `notify_props`). *Done when:* the app relaunches signed in, a message sent from the web client appears within a second, and no four-second timer remains.
2. **Shell.** Raise the deployment target, restructure the window as sidebar, content and inspector, adopt the system toolbar, add the sidebar sections with unread state. *Done when:* the sidebar matches screen 1's structure with live counts and the window uses system glass throughout.
3. **Follow levels.** Read and write levels, the picker, the shortcuts, sidebar grouping. *Done when:* changing a level in MFlow is visible in the web client's channel notification settings and the reverse.
4. **Inbox.** Item assembly, the view, triage keys, inline reply, mark read and unread, badge. *Done when:* every rule under "What the Inbox contains" has a store test, and a full triage pass can be done from the keyboard.
5. **Timeline and attachments.** Markdown, threads inspector, download cache, inline plots, PDF cards, Quick Look, open in Preview, drag out, composer staging and upload. *Done when:* a single-page PDF posted from another client appears inline, Space opens the system panel and steps through the conversation's attachments, and double-click opens Preview.
6. **Files and ⌘K.**
7. **System integration**, in this order: notifications, menu bar item, Focus filter, Spotlight, share extension, command-line tool and Shortcuts, pinned plots.

Phases 6 and 7 are independent of each other.

## Open questions for the owner

- Does CERN's server have `channel_auto_follow_threads`, collapsed reply threads, and file content extraction enabled?
- Is 20 MB the right automatic-download limit for PDFs on the CERN network and off it?
- Should "Follow everything" also raise banners? The design says no (Inbox only).
- Minimum macOS version: 26 or 27?

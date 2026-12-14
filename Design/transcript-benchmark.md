# Warm channel switching

Run `just benchmark-transcript` on an unlocked Mac. The Release tests open a succession of synthetic workspace windows. Only builds with `MFLOW_TRANSCRIPT_BENCHMARK` include the alternative renderers, AppKit toolbar and frame probe. The fixture uses a local URL protocol and a nonpersistent WebKit document.

## What the app retains

The main window keeps the current channel and at most one previous transcript. Returning directly to a read channel can reuse the laid-out message rows. The previous transcript holds its own snapshot of up to 400 posts. It releases the editor and attachment cards, preserves their layout space and stops participating in input, accessibility and read receipts. Each return creates a fresh read visit and composer and still requests the latest page.

Reuse requires the same posts and read cursor. Unread activity, history navigation, a message jump, a queued send or leaving the bottom of the conversation can prevent reuse. The app drops the previous view when another channel replaces it, the user leaves channel navigation, the account changes, access is lost or macOS signals memory pressure. This cache is in memory only. SQLite retention and independent conversation windows are unchanged.

## What the test measures

`testWarmSwitches` alternates between a DM and a public channel. It compares rebuilding the screen (`swiftUI`) with the app's two-screen cache (`cached`). `testRotatingChannels` cycles through two DMs and two public channels so every switch misses the view cache. Both assert whether the app actually reused a transcript on every measured selection. `testRendererExperiments` runs the alternative implementations separately.

Each conversation has 80 decoded posts with alternating authors and a second line every fourth message. The timeline starts with the latest 40 rows. There are no attachments, unread jumps, network waits for the latest page or live edits. Each window discards four warmup selections and measures 20. Repeating the run in reverse order gives 40 timings per configuration.

The test sets the content size to 1050 × 650 points **after** installing the hosting controller. The previous benchmark set it before installation, which allowed the controller to shrink the window to its fitting size. Those results also timed main-thread text inspection and should be kept separate from these frame measurements.

The timer starts just before `store.select`. ScreenCaptureKit watches only the test process's newly created window. The probe looks for the selected channel's color on its newest row, rejects mixed frames, and takes the first matching WindowServer display timestamp. It retains no pixels. After the measurement a separate check verifies that the expected message is visible in the native view hierarchy or the WebKit viewport. If the display is suspended, the test skips.

These times include workspace updates, layout and compositing. Capture cadence and system load can affect them. They exclude initial page and process startup. The app's earlier `first row appeared` event can fire during SwiftUI prefetch.

## Main-window cache results

In a paired Release run, returning to the previous conversation took **99.7 ms** to the first displayed frame with reuse and **144.0 ms** when rebuilding. The 95th percentiles were **112.5 ms** and **157.9 ms** respectively. All 40 measured returns reused the transcript. This run preceded the final changes to hidden controls, attachment handling and bottom positioning.

The display locked during the follow-up frame test. A separate app-side check of the final cache timed selection through `layoutSubtreeIfNeeded()` and `displayIfNeeded()`, taking the timestamp before checking the window title and visible message. It repeated the check until both matched. The table shows this separate measurement, which excludes the wait for a WindowServer frame. The checked-in benchmark uses the frame probe.

| App-side layout, 40 switches each | Rebuild median | Cache median | Rebuild p95 | Cache p95 |
| --- | ---: | ---: | ---: | ---: |
| Alternate two conversations, all hits | 130.7 ms | 85.6 ms | 142.7 ms | 101.5 ms |
| Rotate four conversations, all misses | 128.5 ms | 122.8 ms | 145.2 ms | 142.2 ms |

The gain was concentrated in immediate returns. The smaller difference on misses could be run-to-run variation. The hosted read-receipt test separately checks that returning to a reused transcript fetches an intervening message and marks it read only after it appears.

## Earlier renderer and toolbar experiments

The original toolbar and the change to Inbox alone were measured in separate control runs with the same corrected size and frame probe. The remaining configurations use the updated SwiftUI toolbar unless marked AppKit toolbar. All results use 40 measured selections.

| Configuration | Median | p95 |
| --- | ---: | ---: |
| Previous SwiftUI toolbar | 175.5 ms | 195.8 ms |
| Stable Inbox item alone | 172.3 ms | 192.6 ms |
| Updated SwiftUI toolbar | 158.5 ms | 191.8 ms |
| AppKit toolbar, standard SwiftUI transcript | 144.0 ms | 156.2 ms |
| WebKit transcript | 101.5 ms | 119.4 ms |
| Retained SwiftUI transcripts | 125.9 ms | 144.8 ms |
| Mounted screens, updated SwiftUI toolbar | 60.8 ms | 72.0 ms |
| Mounted screens, AppKit toolbar | 69.6 ms | 75.6 ms |
| One-message control | 77.3 ms | 85.0 ms |
| AppKit table with hosted SwiftUI rows | 127.7 ms | 140.5 ms |
| AppKit table with native text fields | 81.0 ms | 89.0 ms |

Keeping the two full screens mounted had the largest effect on repeat visits. The AppKit toolbar improved the standard transcript but added no benefit to the mounted screens in this run. The updated SwiftUI toolbar remains in the app. Its median in an isolated repeat was 150.4 ms, so small differences between runs warrant caution.

## What the alternatives change

- **Updated SwiftUI toolbar** keeps Inbox and Favorites in place across switches. Direct and group messages always go to Inbox. The disabled control explains that setting and provides no rule shortcuts. The same Favorites button handles a single team or opens the team chooser, dismissing the chooser when its target changes.
- **AppKit toolbar** uses an AppKit root view controller and a child SwiftUI hosting controller. Attaching an `NSToolbar` directly to the window with a SwiftUI root allowed SwiftUI to replace it on every selection. The prototype updates native items and menus in place. Tests check toolbar identity, the Search destination, the Read Status menu's channel and Inbox enablement. Commands record their destinations without mutating data. The prototype also changes how the window hosts SwiftUI, so its timing covers both changes.
- **WebKit** reuses a single `WKWebView` and 40 DOM rows. One switch timed out while WebKit logged process suspension. The test now keeps the page running while it briefly detaches between screens. It passes author, time and message as structured data and assigns plain text. The sidebar, composer and SwiftUI toolbar remain native.
- **Retained transcripts** reattach one SwiftUI scroll host per channel, keeping the composer and screen-level state outside the cache.
- **Mounted screens** switch the visibility of two full SwiftUI screens. Each has its own fixed fixture store. This gives an optimistic estimate for repeat visits. The app shares a live store and recreates the active controls.
- **One-message control** leaves the surrounding workspace intact and renders only the newest message.
- **AppKit tables** reuse cells and measured heights. The hosted version draws the real `ChannelMessageRow`. The native version uses plain text fields. The simplified transcripts omit history paging, unread positioning and read receipts.

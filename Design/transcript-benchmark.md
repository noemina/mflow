# Transcript benchmarks

## Scrolling

Run `just benchmark-scroll` on an unlocked Mac. Leave the synthetic windows uncovered and the pointer outside the transcript. The Release test takes about three minutes after the build. It uses the main workspace, a temporary attachment cache and a local URL protocol. It does not access an account or save window images.

The test prints results after each complete round. An occluded window or suspended screen capture skips that round. To repeat one round, pass its number (1–4), for example `just benchmark-scroll 4`.

Each 1050 × 650 point window opens a 200-message conversation at the newest post. A message jump makes the full history available before timing. A display link moves the native scroll view up 5,400 points over three seconds, then repeats from the bottom. It compensates for late callbacks. This exercises lazy layout, card visibility and rendering. It excludes trackpad input, momentum, history paging and network latency.

Each workload runs once in each of four positions. Authors alternate and every fourth post has two lines. The text control has no attachments. The other workloads have one image every third post. The placeholder control draws the 4:3 cards with transfers disabled. The image cases use striped PNGs with distinct file IDs, either 1024 × 768 or 1024 × 576. The shorter wide cards can expose additional rows, so the test prepares those extra previews before repeating. It verifies that new previews load on the first pass, no new ones load on the repeat, and the stripes appear in the captured content. A repeat can still involve disk access and raster work.

The output reports two sets of intervals in milliseconds. `display` uses WindowServer timestamps for changes in a sampled region of the transcript. `main` measures the time between main-thread display-link callbacks. Each includes the median, p95, maximum and counts of gaps over 25 and 50 ms. `mainCPUms` is main-thread CPU time during the pass. Capture can miss updates or register a preview appearing without motion. The capture rate can also differ from the screen's maximum refresh rate, so these counts cannot establish the exact number of dropped frames.

The test verifies that the clip view accepted the full input distance. `moved` measures the change in distance from the document bottom after layout settles. `maxCorrection` is the largest change in that offset between callbacks after subtracting the requested movement. A change in estimated content height can affect both values. They do not track an individual message on screen.

### Before the scroll optimizations on 14 December 2026

Release build of the local working tree on macOS 27.2.1, including the in-progress tighter message spacing. The screen reported a 120 Hz maximum. The typical interval between captured changes was 16.7 ms. The table gives the median of three per-pass results from rounds 1–3, covering 24 three-second scrolls. The fourth round lost visibility, failed its capture coverage check and was excluded in full. Retries skipped while the window was occluded.

| Content | Pass | Captured changes | Gaps over 25 ms | Captured p95 | Main callback p95 |
| --- | --- | ---: | ---: | ---: | ---: |
| Text only | First | 176 | 4 | 18.3 ms | 10.8 ms |
| Text only | Repeat | 176 | 3 | 18.0 ms | 10.9 ms |
| 4:3 placeholders | First | 163 | 15 | 33.5 ms | 16.7 ms |
| 4:3 placeholders | Repeat | 170 | 9 | 32.9 ms | 16.7 ms |
| 4:3 previews | First | 162 | 17 | 33.6 ms | 15.9 ms |
| 4:3 previews | Repeat | 167 | 11 | 33.3 ms | 16.9 ms |
| 16:9 previews | First | 167 | 12 | 33.3 ms | 15.3 ms |
| 16:9 previews | Repeat | 166 | 13 | 33.4 ms | 16.7 ms |

The first image passes loaded ten new previews each and repeats loaded zero. Gaps persisted on repeat and were also common with the same-size placeholders. This points to work shared by the attachment rows as a useful profiling target. The comparison cannot isolate the cost of any single view or callback. At equal scroll speed, more individual posts enter the viewport in the text control.

All 24 included passes moved 5,400 points with no measured correction. In an earlier trial a wide-image pass ended 4,485 points from the bottom. The discrepancy did not recur in the measured rounds. The intervals show uneven scrolling even when the measured offset stays on course.

### Profiling the hover actions

For a separate diagnostic run, temporary instrumentation tested whether each row or card contained a fixed point 240 points from the top and left of the scroll view. This drove the app's hover handlers without moving the system pointer. The normal benchmark above uses native hover. These diagnostics omitted screen capture and measured main-thread display-link callbacks. They include the cost of the synthetic hit tests.

With text, the pointer crossed 106 messages in three seconds. In the original implementation, the first pass had a callback p95 of 27.2 ms. Keeping the hover highlight and omitting the action buttons reduced it to 14.1 ms. In separate stack samples taken with `sample` at 2 ms intervals, button-related calls appeared in 49 of 772 main-thread samples with the controls and 4 of 752 without them. Timing runs excluded the sampler.

The next comparison toggled only the scroll delay in the same Release binary. Each cell shows the first pass followed by the repeat.

| Workload | Message actions | Main CPU per 3 s | Callback p95 | Rows showing actions |
| --- | --- | ---: | ---: | ---: |
| Text | Immediate | 2,662 / 2,694 ms | 24.3 / 25.0 ms | 106 / 106 |
| Text | After scrolling | 1,616 / 1,624 ms | 10.5 / 10.4 ms | 1 / 1 |
| 4:3 previews | Immediate | 1,282 / 1,424 ms | 12.8 / 16.7 ms | 31 / 31 |
| 4:3 previews | After scrolling | 1,275 / 1,414 ms | 17.0 / 18.2 ms | 1 / 1 |

The row counts include 200 ms after scrolling. Actions return after 80 ms without a vertical offset change. Attachment hover stayed live for Quick Look and reached ten cards in each image pass.

On images, delaying the controls alone gave no consistent timing improvement. The profiles showed extra SwiftUI layout work when cards updated. Image preparation ran on worker threads. Revisiting ten cached previews originally evaluated thumbnail bodies 128 times. The diagnostic build reduced that to 30 by avoiding redundant URL updates and acquiring cached leases directly. It also tried bypassing the grouping view for single attachments. The counts measure SwiftUI work.

After restoring normal attachment grouping, one capture run with the hover and cache changes measured a p95 of 32.5 ms on the first 4:3 pass and 32.9 ms on repeat. Those passes still had 19 and 13 gaps over 25 ms. The striped previews make movement easier to detect than a solid placeholder, which can fill the probe's sampling area. The measurements do not establish a visible improvement for image-heavy conversations.

## Warm channel switching

Run `just benchmark-transcript` on an unlocked Mac. The Release tests open a succession of synthetic workspace windows. Only builds with `MFLOW_TRANSCRIPT_BENCHMARK` include the alternative renderers, AppKit toolbar and frame probe. The fixture uses a local URL protocol and a nonpersistent WebKit document.

### What the app retains

The main window keeps the current channel and at most one previous transcript. Returning directly to a read channel can reuse the laid-out message rows. The previous transcript holds its own snapshot of up to 400 posts. It releases the editor and attachment cards, preserves their layout space and stops participating in input, accessibility and read receipts. Each return creates a fresh read visit and composer and still requests the latest page.

Reuse requires the same posts and read cursor. Unread activity, history navigation, a message jump, a queued send or leaving the bottom of the conversation can prevent reuse. The app drops the previous view when another channel replaces it, the user leaves channel navigation, the account changes, access is lost or macOS signals memory pressure. This cache is in memory only. SQLite retention and independent conversation windows are unchanged.

### What the test measures

`testWarmSwitches` alternates between a DM and a public channel. It compares rebuilding the screen (`swiftUI`) with the app's two-screen cache (`cached`). `testRotatingChannels` cycles through two DMs and two public channels so every switch misses the view cache. Both assert whether the app actually reused a transcript on every measured selection. `testRendererExperiments` runs the alternative implementations separately.

Each conversation has 80 decoded posts with alternating authors and a second line every fourth message. The timeline starts with the latest 40 rows. There are no attachments, unread jumps, network waits for the latest page or live edits. Each window discards four warmup selections and measures 20. Repeating the run in reverse order gives 40 timings per configuration.

The test sets the content size to 1050 × 650 points **after** installing the hosting controller. The previous benchmark set it before installation, which allowed the controller to shrink the window to its fitting size. Those results also timed main-thread text inspection and should be kept separate from these frame measurements.

The timer starts just before `store.select`. ScreenCaptureKit watches only the test process's newly created window. The probe looks for the selected channel's color on its newest row, rejects mixed frames, and takes the first matching WindowServer display timestamp. It retains no pixels. After the measurement a separate check verifies that the expected message is visible in the native view hierarchy or the WebKit viewport. If the display is suspended, the test skips.

These times include workspace updates, layout and compositing. Capture cadence and system load can affect them. They exclude initial page and process startup. The app's earlier `first row appeared` event can fire during SwiftUI prefetch.

### Main-window cache results

In a paired Release run, returning to the previous conversation took **99.7 ms** to the first displayed frame with reuse and **144.0 ms** when rebuilding. The 95th percentiles were **112.5 ms** and **157.9 ms** respectively. All 40 measured returns reused the transcript. This run preceded the final changes to hidden controls, attachment handling and bottom positioning.

The display locked during the follow-up frame test. A separate app-side check of the final cache timed selection through `layoutSubtreeIfNeeded()` and `displayIfNeeded()`, taking the timestamp before checking the window title and visible message. It repeated the check until both matched. The table shows this separate measurement, which excludes the wait for a WindowServer frame. The checked-in benchmark uses the frame probe.

| App-side layout, 40 switches each | Rebuild median | Cache median | Rebuild p95 | Cache p95 |
| --- | ---: | ---: | ---: | ---: |
| Alternate two conversations, all hits | 130.7 ms | 85.6 ms | 142.7 ms | 101.5 ms |
| Rotate four conversations, all misses | 128.5 ms | 122.8 ms | 145.2 ms | 142.2 ms |

The gain was concentrated in immediate returns. The smaller difference on misses could be run-to-run variation. The hosted read-receipt test separately checks that returning to a reused transcript fetches an intervening message and marks it read only after it appears.

### Earlier renderer and toolbar experiments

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

### What the alternatives change

- **Updated SwiftUI toolbar** keeps Inbox and Favorites in place across switches. Direct and group messages always go to Inbox. The disabled control explains that setting and provides no rule shortcuts. The same Favorites button handles a single team or opens the team chooser, dismissing the chooser when its target changes.
- **AppKit toolbar** uses an AppKit root view controller and a child SwiftUI hosting controller. Attaching an `NSToolbar` directly to the window with a SwiftUI root allowed SwiftUI to replace it on every selection. The prototype updates native items and menus in place. Tests check toolbar identity, the Search destination, the Read Status menu's channel and Inbox enablement. Commands record their destinations without mutating data. The prototype also changes how the window hosts SwiftUI, so its timing covers both changes.
- **WebKit** reuses a single `WKWebView` and 40 DOM rows. One switch timed out while WebKit logged process suspension. The test now keeps the page running while it briefly detaches between screens. It passes author, time and message as structured data and assigns plain text. The sidebar, composer and SwiftUI toolbar remain native.
- **Retained transcripts** reattach one SwiftUI scroll host per channel, keeping the composer and screen-level state outside the cache.
- **Mounted screens** switch the visibility of two full SwiftUI screens. Each has its own fixed fixture store. This gives an optimistic estimate for repeat visits. The app shares a live store and recreates the active controls.
- **One-message control** leaves the surrounding workspace intact and renders only the newest message.
- **AppKit tables** reuse cells and measured heights. The hosted version draws the real `ChannelMessageRow`. The native version uses plain text fields. The simplified transcripts omit history paging, unread positioning and read receipts.

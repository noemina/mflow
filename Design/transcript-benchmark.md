# Transcript benchmarks

## Scrolling

Run `just benchmark-scroll` on an unlocked Mac. Leave the synthetic windows uncovered and the pointer outside the transcript. The Release test takes about three minutes after the build. It uses the main workspace, a temporary attachment cache and a local URL protocol. It does not access an account or save window images.

The suite runs one app-side profile and four display capture rounds. It prints capture results after each complete round. An occluded window or suspended screen capture skips that round. To repeat one round, pass its number (1–4), for example `just benchmark-scroll 4`.

Run `just benchmark-scroll-layout` for the app-side profile alone. It works without screen capture and reports whether the window was visible at the end of each pass. It runs the 4:3 case twice, bracketing a 16:9 case with dimensions in the file metadata (`wideSized`) and the text control. `cpuP95`, `cpuP99` and `cpuMax` measure main-thread CPU milliseconds between successive callbacks. They exclude time waiting for the next callback. To compare runs, use the same display and check the reported refresh rate.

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

### Layout profiling

The follow-up used a 60 Hz screen. In one diagnostic pass with preloaded previews, 30 of 31 callback intervals that used more than 8.33 ms of main-thread CPU included building a new message row. Removing card gestures, visibility handling or author tracking individually left most of the spikes. An eager stack of 50 messages increased opening time and CPU work. A separate short-history lazy run failed its distance checks as the estimated height changed. The comparisons below use the full 200-message fixture.

The optimized layout keeps the lazy stack, reserves a fixed column for avatars and sizes images independently of their loading UI. File dimensions supply the initial aspect ratio when available. For example, a 500-point-wide 16:9 image can start at 281 points tall instead of shrinking from 375 points after inspection. Each card observes its own file's metadata and URLs. Cached rasters are available during the first layout pass, while file access and decoding remain asynchronous.

Each Release profile below includes six image passes of three seconds each, four with 4:3 previews and two with 16:9 previews. The baseline includes the hover delay and lease changes. The two text passes per profile are reported separately.

| App-side measurement | Baseline | Updated, run 1 | Updated, run 2 |
| --- | ---: | ---: | ---: |
| 4:3 callback gaps over 25 ms | 24 | 12 | 12 |
| 16:9 callback gaps over 25 ms | 7 | 0 | 2 |
| All image callback gaps over 25 ms | 31 | 12 | 14 |
| Total main-thread CPU across 18 s of images | 5.90 s | 5.97 s | 6.03 s |
| Text callback gaps over 25 ms | 0 | 0 | 1 |

All image passes moved 5,400 points with no measured offset correction. Known-size wide images exposed 12 new previews on the first pass, up from ten. The updated runs had fewer long intervals with slightly more total main-thread CPU. Some windows were occluded, so these app-side timings cannot establish a displayed frame rate.

A separate capture of round 3 with the updated window fully visible at 60 Hz still showed uneven updates. The p95 intervals between captured changes on the first and repeat passes were 31.8 and 35.0 ms for 4:3 previews, 33.3 and 35.3 ms for 16:9 previews without dimensions, and 34.6 and 33.7 ms for text.

I also ran the same capture on commit `513bffe` at 60 Hz. Two attempts failed the 4:3 distance check (4,108 and 1,230 points) and a third was occluded. The 4:3 repeats then loaded new previews, so there is no comparable 4:3 baseline. One run completed the remaining workloads. Both wide-image passes traveled the full distance with the expected preview counts and no measured correction. The earlier build had 30 and 30 captured gaps over 25 ms, with p95 intervals of 30.9 and 32.4 ms. The updated build had 21 and 39 gaps. This single pair shows no reduction in the total number of long gaps on screen.

## Comparing scroll renderers with local message layouts

For manual scrolling, run `just preview-native-scroll`. The Release test host opens **MFlow — Native AppKit Preview** with the image-heavy sample selected. Switch to **Mixed** to try mostly text. Closing the preview ends the session. This mode uses the same anonymized layouts and generated images as the measurements below, without automated scrolling or screen capture.

These commands opt in to reading cached message layouts in the MFlow test host. The standard synthetic benchmarks and ordinary builds exclude this reader. Run on an unlocked Mac, leave the pointer outside the transcript and keep each test window uncovered. The full comparison takes about 100 seconds after compilation. The production-only commands each take about 20 seconds.

```sh
just benchmark-scroll-production app
just benchmark-scroll-production display
just benchmark-scroll-cached app
just benchmark-scroll-cached app reverse
just benchmark-scroll-cached display
just benchmark-scroll-cached display reverse
```

Each invocation builds two in-memory fixtures and runs one renderer at a time with XCTest parallelism disabled. A new invocation takes a new sample, so check the printed row, grouping and image counts before combining results. Discard interrupted captures. A skipped XCTest can still produce a successful build.

### What gets replayed

Only the extra `MFLOW_CACHED_SCROLL_BENCHMARK` build flag enables access to the local cache. The reader opens workspace SQLite databases read-only, extracting top-level, non-system messages and optional image dimensions from metadata or indexed summaries. It generates new words of similar lengths, preserving line breaks, adjacent author grouping and some inline formatting. Links use `example.invalid`. It supplies mock authors, dates, IDs and filenames. Original text, identities and images never enter the benchmark window. The loader uses generated striped PNGs and an isolated disk cache, with no requests to Mattermost.

Each fixture combines the last 25 eligible posts from four conversations. The mixed sample selects blocks closest to the mean image count. The image-heavy sample puts the highest image count last, where scrolling begins. Each post retains at most one image, with aspect ratios limited to 0.75–3 and a 4:3 fallback. This tests preview transfer, decoding and layout with known dimensions. It excludes the original encodings, multi-image groups, other files, reactions and thread controls.

### What gets measured

The comparison opens the same workspace shell with 100 messages per renderer. The SwiftUI baselines lay out the channel rows in a lazy or eager vertical stack. Both prototype AppKit tables cache row heights at the current width and reuse cells. One rebinds the SwiftUI message row inside an `NSHostingView`. The other uses native text fields, attributed text, initials avatars and image views. The native prototype supports the sampled content, with no production message actions, full Markdown rendering, editing or live history updates. Native text layout also produces slightly different row heights.

The fifth renderer, `production`, uses the actual channel screen. Channels, DMs and threads share a native table. It reuses AppKit cells for ordinary text, web links, inline formatting and single images. SwiftUI cells handle workspace references, emoji shortcodes, equations, code blocks, thread chips, reactions, saved or pinned status, galleries and other files. The table measures rows at the available width and tracks the top visible row and offset through changes. The main channel still opens a recent slice first and includes older cached messages when scrolling reaches the top.

Every pass applies 3,600 points of input over three seconds, starting at the bottom. The first pass loads new previews. The repeat checks for zero new previews. The driver verifies the input distance separately from the final distance to the bottom. A lazy stack can revise its estimated height, so the latter can change without an equivalent visible jump. The display runs check for actual preview bands in the window and time changes using the same frame probe as the synthetic benchmark.

`openMS` starts before constructing the controller and window and ends when layout exposes the end of the document. It includes any up-front row measurement and excludes waiting for preview pixels or a display timestamp. `openMB` and `deltaMB` are changes in process physical footprint in MiB after opening and scrolling respectively. Only use these as rough indications in app-only runs. Shared caches, allocator reuse and screen capture can dominate individual differences.

### Local layout replay on 14 December 2026

Release on a 60 Hz display. The mixed fixture had 4 image posts, 37 grouped posts and 11 multiline posts. The image-heavy fixture had 25, 19 and 17 respectively. Dimensions were available for all four mixed images and 23 of the other 25. Both tables reused cells on every pass. Across the two scrolls of the image-heavy fixture the native table allocated seven cells and reused them 28 times.

The following totals combine the forward and reverse app-only runs. Each row covers four three-second scrolls. Opening times and changes in process footprint after the repeat show both run orders. Some reverse-order windows were occluded. The large positive and negative memory changes make those figures unsuitable for ranking the renderers.

| Sample | Renderer | Main CPU in 12 s | Callback gaps over 25 ms | Open, ms | Footprint change, MiB |
| --- | --- | ---: | ---: | ---: | ---: |
| Mixed | Lazy SwiftUI | 4.82 s | 8 | 446 / 278 | +67 / +44 |
| Mixed | Eager SwiftUI | 5.47 s | 5 | 464 / 479 | +94 / +39 |
| Mixed | Hosted SwiftUI | 4.13 s | 34 | 455 / 419 | +51 / −132 |
| Mixed | Native AppKit | 2.73 s | 2 | 223 / 203 | +183 / +96 |
| Image-heavy | Lazy SwiftUI | 3.48 s | 5 | 289 / 265 | +64 / +26 |
| Image-heavy | Eager SwiftUI | 5.49 s | 4 | 566 / 538 | +148 / +84 |
| Image-heavy | Hosted SwiftUI | 2.76 s | 16 | 472 / 427 | +88 / −3 |
| Image-heavy | Native AppKit | 1.57 s | 1 | 266 / 216 | +18 / +36 |

All paths loaded three new mixed previews on the first pass. On the image-heavy fixture the hosted table started with two previews and loaded nine. The others started with one and loaded ten. Repeats loaded none. The native document was about 6–7% taller than the eagerly laid out SwiftUI document, so equal input distances can traverse different numbers of messages. The lazy stack's largest single correction to estimated distance from the bottom was 600 points in the mixed app-only runs. No such corrections appeared in the other renderers.

The separate display comparison includes two complete, visible runs in opposite orders. One interrupted reverse attempt was excluded. Every pass showed preview bands in the captured window. Each row combines 12 seconds, and the p95 column gives the range of the four per-pass 95th percentiles. The last two count columns overlap.

| Sample | Renderer | Captured changes | Gaps over 25 ms | Gaps over 50 ms | p95 range, ms |
| --- | --- | ---: | ---: | ---: | ---: |
| Mixed | Lazy SwiftUI | 577 | 142 | 5 | 32.6–34.8 |
| Mixed | Eager SwiftUI | 629 | 91 | 2 | 24.0–33.9 |
| Mixed | Hosted SwiftUI | 600 | 119 | 3 | 32.8–39.6 |
| Mixed | Native AppKit | 656 | 70 | 0 | 27.2–33.5 |
| Image-heavy | Lazy SwiftUI | 600 | 83 | 11 | 33.6–49.3 |
| Image-heavy | Eager SwiftUI | 520 | 192 | 0 | 33.6–34.4 |
| Image-heavy | Hosted SwiftUI | 638 | 51 | 17 | 33.3–49.4 |
| Image-heavy | Native AppKit | 665 | 63 | 0 | 31.2–33.4 |

Native AppKit was the strongest overall candidate. It used 55% less main-thread CPU than the lazy stack on the image-heavy sample and 43% less on the mixed sample. It also delivered the most captured changes in each workload and had no captured gaps over 50 ms. Hosting SwiftUI in reusable cells had the fewest image-heavy gaps over 25 ms, but one third of those exceeded 50 ms. Eager SwiftUI helped the mixed sample and struggled with images even after all previews were cached.

These prototype measurements predate production integration and cover two short samples from one machine at 60 Hz. Even the fastest renderer showed some uneven intervals.

### Integrated AppKit transcript on 14 December 2026

The production renderer ran on the same 60 Hz Mac and matched the earlier sample counts for messages, images, grouping and multiline text. Two Release runs each replayed both fixtures, first with new previews and then with cached previews. Each row below covers four three-second scrolls. One image-heavy repeat was occluded during CPU measurement. The SwiftUI and prototype columns use the earlier runs above, so differences also include run-to-run variation.

| Sample | Lazy SwiftUI CPU | Prototype CPU | Integrated CPU | Integrated open, ms |
| --- | ---: | ---: | ---: | ---: |
| Mixed | 4.82 s | 2.73 s | 2.93 s | 344 / 402 |
| Image-heavy | 3.48 s | 1.57 s | 1.60 s | 228 / 238 |

Main-thread CPU fell by 39% on mixed messages and 54% on image-heavy messages relative to the earlier lazy stack. Every integrated pass moved 3,600 points without a measured offset correction. First passes loaded three new previews on mixed messages and ten on image-heavy messages. Repeats loaded none.

One separate display run completed with both windows visible. Two interrupted attempts were discarded. Each row covers six seconds of scrolling. The gap counts overlap. No 120 Hz display run was available.

| Sample | Captured changes | Gaps over 25 ms | Gaps over 50 ms | First / repeat p95, ms |
| --- | ---: | ---: | ---: | ---: |
| Mixed | 325 | 34 | 0 | 33.6 / 32.9 |
| Image-heavy | 349 | 9 | 0 | 22.7 / 18.5 |

The mixed sample still showed uneven delivery. These fixtures exercise generated previews, ordinary text, links and grouping. They do not predict the cost of a conversation full of equations, reactions, or other hosted content.

### Scrolling with fewer live controls on 14 December 2026

Use the same local fixtures and keep the benchmark window uncovered. Run each command separately.

```sh
just benchmark-scroll-controls
just benchmark-scroll-controls display
just benchmark-scroll-documents
just benchmark-scroll-documents display
```

The first pair isolates the cost of attaching controls to reusable native rows. Both variants use the integrated table and draw the same author label. `liveTable` keeps the text fields, author button and hover views attached. In `production`, a row that enters during scrolling draws the text fields' existing cells directly. Rows already in view retain their controls, including any active text selection. Images stay live. A mouse-down restores the target row before hit testing, and 80 ms of scroll inactivity restores the remaining rows before refreshing hover. Accessibility and VoiceOver keep the controls attached throughout.

Two runs on the same 60 Hz display used the 100-message fixtures above. Each row combines four three-second passes, two with new previews and two repeats. CPU and display measurements came from separate runs. The app-only run measured `liveTable` first and capture measured `production` first. The first comparison included diagnostic counters that were removed before the second. All passes moved 3,600 points with no measured offset corrections.

| Sample | Controls | Main CPU in 12 s | Captured changes | Gaps over 25 ms | Longest gap |
| --- | --- | ---: | ---: | ---: | ---: |
| Mixed | Always attached | 2.96 s | 653 | 69 | 35.4 ms |
| Mixed | Deferred | 2.18 s | 708 | 8 | 37.9 ms |
| Image-heavy | Always attached | 1.79 s | 686 | 31 | 34.3 ms |
| Image-heavy | Deferred | 1.50 s | 707 | 9 | 36.1 ms |

Deferring controls saved 26% of main-thread CPU on the mixed sample and 16% on the image-heavy sample. Long gaps became less frequent, though the worst gap was slightly longer in both samples. These intervals measure changes in the captured window. They exclude restoring the controls after the scroll ends. Results at 120 Hz and with physical trackpad input remain unmeasured.

### Pre-rendering the entire document

The second pair compares the production table with two experimental documents. `liveDocument` keeps 100 native cells mounted, loading previews as they become visible. `tiles` renders every message and generated preview into static image tiles up to 768 points tall. Its opening time includes preparing all previews and rasterizing the entire document. The other renderers can open before the previews finish loading. The app-only pass also includes an empty table with the native row heights. Blank rows have no visible motion for the display probe to measure.

A separate Release run used the same 60 Hz display. Each row covers the first scroll and the cached repeat, six seconds total. All the visible renderers used the same 800 × 590 point viewport. The two experimental documents omit the day separator above the measured range. The table below uses the app-only run for opening and CPU time and the display run for the last two columns.

| Sample | Renderer | Open, ms | Main CPU in 6 s | Captured changes | Gaps over 25 ms |
| --- | --- | ---: | ---: | ---: | ---: |
| Mixed | Empty table | 383 | 0.49 s | — | — |
| Mixed | Static tiles | 512 | 0.27 s | 356 | 3 |
| Mixed | 100 live cells | 350 | 2.84 s | 273 | 90 |
| Mixed | Production table | 252 | 1.13 s | 354 | 4 |
| Image-heavy | Empty table | 223 | 0.37 s | — | — |
| Image-heavy | Static tiles | 865 | 0.27 s | 357 | 1 |
| Image-heavy | 100 live cells | 369 | 2.84 s | 274 | 88 |
| Image-heavy | Production table | 253 | 0.73 s | 355 | 3 |

The tiles use 75 MiB for mixed messages and 198 MiB for image-heavy messages at 2×. These are raw pixel sizes, excluding decoded previews and compositor resources. They provide a reference for smooth motion at the cost of extra preparation time and losing interaction. Keeping every cell alive also avoids reuse, but costs more CPU than the table even on repeats. The app retains the reusable table without a document-sized image cache.

## Warm channel switching

Run `just benchmark-transcript` on an unlocked Mac. The Release tests open a succession of synthetic workspace windows. Only builds with `MFLOW_TRANSCRIPT_BENCHMARK` include the alternative renderers, AppKit toolbar and frame probe. The fixture uses a local URL protocol and a nonpersistent WebKit document.

### What the app retains

The main window keeps the current channel and at most one previous transcript. Returning directly to a read channel can reuse the laid-out message rows. The previous transcript holds its own snapshot of up to 400 posts. It releases the editor and attachment cards, preserves their layout space and stops participating in input, accessibility and read receipts. Each return creates a fresh read visit and composer and still requests the latest page.

Reuse requires the same posts and read cursor. Unread activity, history navigation, a message jump, a queued send or leaving the bottom of the conversation can prevent reuse. The app drops the previous view when another channel replaces it, the user leaves channel navigation, the account changes, access is lost or macOS signals memory pressure. This cache is in memory only. SQLite retention and independent conversation windows are unchanged.

### What the test measures

`testWarmSwitches` alternates between a DM and a public channel. It compares rebuilding the screen (historically labeled `swiftUI`) with the app's two-screen cache (`cached`). Both now use the production table. `testRotatingChannels` cycles through two DMs and two public channels so every switch misses the view cache. Both assert whether the app actually reused a transcript on every measured selection. `testRendererExperiments` runs the alternative implementations separately.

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

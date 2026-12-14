# Warm channel switching

Run `just benchmark-transcript` on a Mac with a desktop session. The recipe builds optimized Release code with testability enabled. Only builds with `MFLOW_TRANSCRIPT_BENCHMARK` expose the alternate transcript renderers. The test opens and closes windows and uses a local URL protocol for fixture requests.

## Workload

Each run alternates between a DM and a channel in a 1050 × 650 workspace window. Each conversation has 80 cached posts from alternating authors. Every fourth message has two lines. All three renderers start with the latest 40 rows. The outer workspace, sidebar, composer and channel selection path are shared.

The test discards four warmup switches per window, measures 20, then repeats in reverse renderer order. The AppKit tables retain their scroll views, rebind visible cells and cache measured heights by post ID at the current width. Assertions verify that both cell reuse and height cache hits occur.

The timer starts before selection and stops at the first successful check for the expected final message in a nonempty visible view rectangle. The test samples on the main actor every 2 ms when the actor is available. Window updates, scheduling and inspection overhead affect these times. This measures view availability, not the physical display time of a frame. The earlier first-row log can fire well before the final message becomes detectable.

## Local Release comparison

Both versions used 40 measured switches per renderer. The updated workspace uses one horizontal stack in place of the nested native split view, keeps the primary pane mounted while adding a divider for Beside, reuses the sorted sidebar directory and avoids resetting unchanged toolbar state.

| SwiftUI stage | Original median | Updated median | Original p95 | Updated p95 |
| --- | ---: | ---: | ---: | ---: |
| Channel body started | 26.0 ms | 1.1 ms | 28.3 ms | 2.7 ms |
| First transcript layout | 46.3 ms | 27.3 ms | 52.5 ms | 29.0 ms |
| First row appeared | 53.3 ms | 27.8 ms | 60.5 ms | 30.3 ms |
| Newest message detected by test | 110.6 ms | 94.3 ms | 128.6 ms | 105.6 ms |

All stages are cumulative from selection. The first three use the app’s `ConversationOpen` events. The updated build also records when the bottom marker enters the visible area, with a median of 32.1 ms in this run. The marker can remain offscreen when opening an unread conversation.

| Renderer, newest message detected | Original median | Updated median | Updated p95 |
| --- | ---: | ---: | ---: |
| SwiftUI | 110.6 ms | 94.3 ms | 105.6 ms |
| NSTableView with hosted ChannelMessageRow | 103.9 ms | 86.6 ms | 99.3 ms |
| NSTableView with native text fields | 90.3 ms | 79.6 ms | 91.1 ms |

The native fields show author, time and plain text. Both prototypes omit transcript features such as history paging, unread positioning and read receipts. This fixture excludes attachments and live mutations. The hybrid table saves about 8 ms on the updated workload, so the app keeps the full SwiftUI transcript.

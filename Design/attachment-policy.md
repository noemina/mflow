# Attachment previews and local storage

## What a reader sees

Images and single-page PDFs with a non-A4 page appear inline at their natural aspect ratio. The inspector provides the filename, type, and size. Recognize A4 by its physical dimensions in either orientation, allowing for rounding. A4 and multipage PDFs use document cards with a first-page thumbnail, filename, type, size, and page count when known. Show a file icon when a preview is unavailable.

## When bytes move

- Visible inline images request a server preview, falling back to a thumbnail when unavailable. Small icons can request a thumbnail. Both sizes share the thumbnail storage budget. Reuse cached images across channels, threads, Inbox, and Files. Use a previously generated thumbnail offline.
- In Files, sync only metadata and request thumbnails for visible items. Never fetch an original just to fill a gallery or list preview. Search the SQLite FTS5 index locally while waiting for server search results.
- In a conversation, a visible PDF can require its original to determine the page dimensions or produce a first-page thumbnail. For an image without a usable server thumbnail, apply the same temporary-download rule. Limit concurrent preview work, share transfers for the same file, rasterize on a worker, then release the temporary original. Keep the PNG so revisiting the row is cheap.
- Opening, Quick Look, saving, copying, pinning, dragging, and forwarding can request the original. An explicit action joins an in-progress transfer for that PDF and can open it as soon as the file is ready.
- Searching and filtering can use records, previously indexed text, and thumbnail data. Notifications use cached pictures. These operations should not initiate original downloads.

## Retention

| Per-account disk cache | Budget | Trim to | Expire after |
|---|---:|---:|---|
| Encoded thumbnails | 128 MiB | 100 MiB | 30 days since last use |
| Originals | 512 MiB | 400 MiB | 7 days since last use |

Evict least recently used files independently in each cache. Keep an active preview, export, or handoff readable until its consumer finishes. An oversized original may use transient disk space while in use. Durable draft and queued-upload copies belong to their composer or outbox item. The user owns files exported with Save As. Remove account cache data on sign-out, and remove a file and its thumbnail when its post is deleted or channel access is lost.

## Quick Look

Space starts or joins the transfer. Show progress at the source while waiting. A second Space or Escape cancels the pending preview. Hand the panel the requested local URL at first presentation. During navigation, keep the previous item visible until the requested one is ready. Closing or switching windows must not let a late completion reopen a panel.

## Implementation and verification

Use the authenticated Mattermost client, Image I/O, PDFKit, and the existing renderer. Keep disk scans, eviction, and rasterization off the main actor. Defer Nuke unless adopting its image pipeline would replace the app's thumbnail scheduling and caching.

Exercise independent byte and age eviction, protection of active and oversized files, legacy cache entries, account cleanup, thumbnail-only browsing, PDF classification, reuse of a transfer on Space, and Quick Look navigation during an uncached download.

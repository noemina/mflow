#if MFLOW_TRANSCRIPT_BENCHMARK
import AppKit
import CoreMedia
import ImageIO
import SwiftUI
import Synchronization
import XCTest
@testable import MFlow
@testable import MFlowCore

/// Exercise the ordinary preview transfer, inspection, disk cache and raster paths
/// without using the network. Each file gets its own URL and cache entry.
private final class ScrollPreviewProtocol: URLProtocol {
    static let standard = bands(height: 768)
    static let wide = bands(height: 576)

    private static let samples = Mutex([String: Data]())

    static func prepare(_ posts: [MMPost]) {
        let images = posts.flatMap(\.files).reduce(into: [String: Data]()) { data, file in
            data[file.id] = bands(height: file.height ?? 768)
        }
        samples.withLock { $0 = images }
    }

    private static func bands(height: Int) -> Data {
        let context = CGContext(data: nil, width: 1024, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for y in stride(from: 0, to: height, by: 32) {
            context.setFillColor(red: 1, green: 0.4, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: y, width: 1024, height: 12))
            context.setFillColor(red: 0, green: CGFloat(y) / CGFloat(height), blue: 0.7, alpha: 1)
            context.fill(CGRect(x: 0, y: y + 12, width: 1024, height: 20))
        }
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        return url.path.hasPrefix("/api/v4/files/") && url.lastPathComponent == "preview"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let id = url.deletingLastPathComponent().lastPathComponent
        let data = Self.samples.withLock { $0[id] } ?? (id.hasPrefix("wide") ? Self.wide : Self.standard)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "image/png", "Content-Length": String(data.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// A delayed main-thread callback must advance further, or a slower view would
/// get a lighter workload. Use relative motion as LazyVStack refines its extent.
@MainActor
private final class ScrollDriver: NSObject {
    static let duration = 3.0
    let distance: CGFloat
    let scroll: NSScrollView
    private(set) var ticks: [UInt64] = []
    private(set) var travel: CGFloat = 0
    private var lastOffset: CGFloat
    private(set) var largestCorrection: CGFloat = 0
    // A long callback interval can also be time waiting for the display link.
    // Sample thread CPU on the same boundaries to distinguish the two.
    private var cpu: [UInt64] = []
    var cpuIntervals: [Double] {
        zip(cpu, cpu.dropFirst()).map { Double($1 - $0) / 1_000_000 }
    }
    private(set) var mainCPUms = 0
    private(set) var finished = false

    init(_ scroll: NSScrollView, startOffset: CGFloat, distance: CGFloat) {
        self.distance = distance
        self.scroll = scroll
        lastOffset = startOffset
    }

    // The stack can revise both its estimated extent and the scroll position
    // between two inputs. Only changes relative to the bottom affect this measure.
    func sampleOffset(_ offset: CGFloat) {
        largestCorrection = max(largestCorrection, abs(offset - lastOffset))
        lastOffset = offset
    }

    @objc func tick(_ link: CADisplayLink) {
        let time = mach_absolute_time()
        cpu.append(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID))
        ticks.append(time)
        let elapsed = CMClockMakeHostTimeFromSystemUnits(time - ticks[0]).seconds
        let target = (distance * min(1, elapsed / Self.duration)).rounded()
        let clip = scroll.contentView
        if let document = scroll.documentView { sampleOffset(document.bounds.height - clip.bounds.maxY) }
        let before = clip.bounds.origin
        clip.scroll(to: NSPoint(x: before.x, y: before.y - (target - travel)))
        let step = before.y - clip.bounds.minY
        travel += step
        lastOffset += step
        scroll.reflectScrolledClipView(clip)
        if elapsed >= Self.duration {
            mainCPUms = Int((cpu[cpu.count - 1] - cpu[0]) / 1_000_000)
            link.invalidate()
            finished = true
        }
    }
}

@MainActor
final class TranscriptScrollBenchmarkTests: XCTestCase {
    private enum Content: String { case text, placeholders, standard, wide, wideSized }

    // Bracket the text and known-size workloads with the same 4:3 control.
    // App-side measurements can continue when the window becomes occluded.
    func testLayoutProfile() async throws {
        _ = (ScrollPreviewProtocol.standard, ScrollPreviewProtocol.wide)
        for content in [Content.standard, .wideSized, .text, .standard] {
            for line in try await measure(content, capture: false) {
                print("Transcript scroll app \(line)")
            }
        }
    }

    // Each workload runs once in each position. A round interrupted by an
    // occluded window can be repeated without rerunning the other orders.
    func testRound1() async throws { try await runRound(1, [.text, .placeholders, .standard, .wide]) }
    func testRound2() async throws { try await runRound(2, [.wide, .standard, .placeholders, .text]) }
    func testRound3() async throws { try await runRound(3, [.standard, .text, .wide, .placeholders]) }
    func testRound4() async throws { try await runRound(4, [.placeholders, .wide, .text, .standard]) }

    private func runRound(_ round: Int, _ order: [Content]) async throws {
        // Generate PNGs outside the measurement. Publish only complete rounds.
        _ = (ScrollPreviewProtocol.standard, ScrollPreviewProtocol.wide)
        var results: [String] = []
        for content in order { results += try await measure(content) }
        for result in results { print("Transcript scroll \(result) round=\(round)") }
    }

    #if MFLOW_CACHED_SCROLL_BENCHMARK
    #if MFLOW_NATIVE_SCROLL_PREVIEW
    // Only the explicit manual preview build waits for a person to close a window.
    private struct NativePreview: View {
        let images: ScrollTable
        let mixed: ScrollTable
        @State private var imageHeavy = true

        var body: some View {
            VStack(spacing: 0) {
                HStack {
                    Picker("Transcript", selection: $imageHeavy) {
                        Text("Image-heavy").tag(true)
                        Text("Mixed").tag(false)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    Spacer()
                    Text("100 anonymized messages").font(.callout).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                Divider()
                ScrollTable.Pane(controller: imageHeavy ? images : mixed)
                    .id(imageHeavy)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minWidth: 460, minHeight: 320)
        }
    }

    func testNativePreview() async throws {
        let workloads = Dictionary(uniqueKeysWithValues: try CachedScrollFixture.workloads())
        let images = try XCTUnwrap(workloads["images"])
        let mixed = try XCTUnwrap(workloads["mixed"])
        ScrollPreviewProtocol.prepare(images + mixed)
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let disk = WorkspaceDisk(root: root.appending(path: "workspaces"))
        let attachments = AttachmentStore(cacheRoot: root.appending(path: "cache"), supportRoot: root.appending(path: "support"))
        attachments.useWorkspaceDisk(disk)
        let store = ChatStore(attachments: attachments)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScrollPreviewProtocol.self, PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        var snapshot = try PresentationFixture.snapshot()
        snapshot.history = ["dm": images + mixed]
        store.apply(snapshot, client: client)
        defer {
            attachments.configure(client: nil, accountID: nil)
            try? disk.remove(snapshot.user.id)
            try? FileManager.default.removeItem(at: root)
        }

        let table = ScrollTable(renderer: .native, store: store, posts: images)
        let preview = NativePreview(images: table, mixed: ScrollTable(renderer: .native, store: store, posts: mixed))
        let window = NSWindow(contentViewController: NSHostingController(rootView: preview))
        window.title = "MFlow — Native AppKit Preview"
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 820, height: 680))
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        let closing = NotificationCenter.default.notifications(named: NSWindow.willCloseNotification, object: window)
        try await Task.sleep(for: .milliseconds(600))
        table.refreshVisibility()
        print("Transcript scroll preview ready visible=\(window.isVisible) cells=\(table.created) previews=\(table.shown.count)")
        for await _ in closing.map({ _ in true }) { break }
    }
    #endif

    func testCachedDocuments() async throws { try await replay([.empty, .tiles, .liveDocument, .production], capture: false) }
    func testCachedDocumentsDisplay() async throws { try await replay([.tiles, .liveDocument, .production], capture: true) }
    func testCachedControls() async throws { try await replay([.liveTable, .production], capture: false) }
    func testCachedControlsDisplay() async throws { try await replay([.production, .liveTable], capture: true) }
    func testCachedProductionDisplay() async throws { try await replay([.production], capture: true) }
    func testCachedProduction() async throws { try await replay([.production], capture: false) }
    func testCachedComposer() async throws { try await replay([.docked, .production], capture: false) }
    func testCachedComposerDisplay() async throws { try await replay([.production, .docked], capture: true) }
    func testCachedRenderers() async throws { try await replay(ScrollRenderer.comparison, capture: false) }
    func testCachedRenderersReverse() async throws { try await replay(ScrollRenderer.comparison.reversed(), capture: false) }
    func testCachedDisplay() async throws { try await replay(ScrollRenderer.comparison, capture: true) }
    func testCachedDisplayReverse() async throws { try await replay(ScrollRenderer.comparison.reversed(), capture: true) }

    private func replay(_ renderers: [ScrollRenderer], capture: Bool) async throws {
        for (label, posts) in try CachedScrollFixture.workloads() {
            ScrollPreviewProtocol.prepare(posts)
            for renderer in renderers {
                MessageInline.clearCache()
                NativeScrollCell.clearCache()
                let lines = try await measure(.standard, capture: capture, renderer: renderer, replay: posts)
                for line in lines { print("Transcript scroll replay=\(label) renderer=\(renderer.rawValue) \(line)") }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }
    #endif

    private func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }

    private func measure(_ content: Content, capture: Bool = true, renderer: ScrollRenderer = .production,
                         replay: [MMPost]? = nil) async throws -> [String] {
        let distance: CGFloat = replay == nil ? 5400 : 3600
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let attachments = AttachmentStore(cacheRoot: root.appending(path: "cache"), supportRoot: root.appending(path: "support"))
        let disk = WorkspaceDisk(root: root.appending(path: "workspaces"))
        attachments.useWorkspaceDisk(disk)
        let store = ChatStore(attachments: attachments)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScrollPreviewProtocol.self, PresentationProtocol.self]
        let client = try MattermostClient(server: URL(string: "https://workspace.invalid")!, token: "fixture", configuration: config)
        var snapshot = try PresentationFixture.snapshot()
        // The hosting controller can outlive the test window, including on a skip.
        // Close the fixture's SQLite connection before deleting its directory.
        let account = snapshot.user.id
        defer {
            attachments.configure(client: nil, accountID: nil)
            try? disk.remove(account)
        }
        snapshot.inbox?.items = []
        snapshot.inbox?.skim = []
        snapshot.inbox?.memberships["dm"]?.lastViewedAt = .distantFuture
        let posts: [MMPost] = try replay ?? PresentationFixture.decode((0..<200).map { i in
            let image = content != .text && i.isMultiple(of: 3)
            var files = image ? [PresentationFixture.file("\(content.rawValue)\(i)", "sample.png")] : []
            if image, content == .wideSized {
                files[0]["width"] = 1024
                files[0]["height"] = 576
            }
            let body = "Message \(i) from the tracking review." + (i.isMultiple(of: 4) ? "\nHere is the latest comparison." : "")
            return PresentationFixture.post("row\(i)", i.isMultiple(of: 2) ? "sam" : "alex", body, i, in: "dm", files: files)
        })
        snapshot.history = ["dm": posts]
        store.apply(snapshot, client: client)
        // Embedded file metadata still creates the same 4:3 cards without a cache or transfers.
        if content == .placeholders {
            attachments.configure(client: nil, accountID: nil)
            attachments.ingest(posts)
        }
        // A jump opens all rows up front, avoiding expansion at the 40-row boundary.
        store.jump(channelID: "dm", postID: posts.last?.id)
        let initialMB = footprintMB()
        let start = CACurrentMediaTime()
        let table = renderer == .native || renderer == .hosted || renderer == .empty
            ? ScrollTable(renderer: renderer, store: store, posts: posts) : nil
        var replacement: TranscriptReplacement?
        if let table { replacement = { _, _ in AnyView(ScrollTable.Pane(controller: table)) } }
        let tiles = renderer == .tiles ? StaticScrollDocument(store: store, posts: posts) : nil
        if let tiles { replacement = { _, _ in AnyView(StaticScrollDocument.Pane(controller: tiles)) } }
        if renderer == .liveDocument {
            let live = EagerScrollDocument(store: store, posts: posts)
            replacement = { _, _ in AnyView(EagerScrollDocument.Pane(controller: live).transcriptHoverViewport(native: true)) }
        }
        let host = NSHostingController(rootView: ConversationView(store: store)
            .environment(\.transcriptReplacement, replacement)
            .environment(\.benchmarkLiveControls, renderer == .liveTable)
            .environment(\.benchmarkDockedComposer, renderer == .docked)
            .environment(\.eagerTranscript, renderer == .eager ? true : renderer == .lazy ? false : nil)
            .attachmentPreview(attachments).environment(store.emoji))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 650),
                              styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        window.contentViewController = host
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(.init(width: 1050, height: 650))
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        if replay != nil {
            // Include constructing the window, initial layout and all height measurements
            // needed to expose the final row. No waiting for image bytes or display capture.
            let deadline = ContinuousClock.now + .seconds(4)
            repeat {
                host.view.layoutSubtreeIfNeeded()
                if let scroll = transcript(in: host.view), let document = scroll.documentView,
                   document.bounds.height > distance,
                   document.bounds.height + scroll.contentInsets.bottom - scroll.contentView.bounds.maxY <= 2 {
                    break
                }
                try await Task.sleep(for: .milliseconds(5))
            } while ContinuousClock.now < deadline
            XCTAssertLessThan(ContinuousClock.now, deadline, "The last message never became visible")
        }
        if let tiles {
            try await tiles.prepare()
            XCTAssertEqual(tiles.preparedImages, posts.flatMap(\.files).count)
            print("Transcript scroll static rasterMiB=\(tiles.preparedBytes / 1_048_576) images=\(tiles.preparedImages)")
        }
        let openMS = Int((CACurrentMediaTime() - start) * 1000)
        try await Task.sleep(for: .milliseconds(600))
        let scroll = try XCTUnwrap(transcript(in: host.view))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertTrue(document.isFlipped)
        XCTAssertEqual(host.view.bounds.width, 1050, accuracy: 1)
        let openDelta = footprintMB() - initialMB
        // Native tables use an explicit inset. Other renderers may include
        // SwiftUI's safe area in their initial scroll offset instead.
        let bottomInset = renderer == .production || renderer == .liveTable || renderer == .docked
            ? scroll.contentInsets.bottom : max(0, scroll.contentView.bounds.maxY - document.bounds.height)
        if replay != nil {
            print("Transcript scroll open renderer=\(renderer.rawValue) ms=\(openMS) deltaMB=\(openDelta) document=\(document.frame.height) viewport=\(scroll.contentView.bounds.size) inset=\(bottomInset) offset=\(document.bounds.height + bottomInset - scroll.contentView.bounds.maxY)")
        }
        let probe = TranscriptFrameProbe(scrolling: true)
        let stream = capture ? try await probe.start(window: window) : nil
        defer { stream?.stopCapture { _ in } }
        let files = posts.flatMap(\.files)
        func loaded() -> Int { files.filter { attachments.thumbnailURL(for: $0) != nil }.count }

        var results: [String] = []
        var crossedPreview = false
        for pass in ["first", "repeat"] {
            // Wide images shrink once inspected. The repeat can reach a few extra files.
            if pass == "repeat", content == .wide {
                for file in files.suffix(16) where attachments.thumbnailURL(for: file) == nil {
                    await attachments.prepare(file, preferPreview: true)
                    let url = try XCTUnwrap(attachments.thumbnailURL(for: file))
                    _ = await AttachmentRenderer.shared.image(url, pdf: false, pixelWidth: Int(500 * window.backingScaleFactor))
                }
            }
            let clip = scroll.contentView
            // Lazy rows can change the estimated height during the return to the bottom.
            for _ in 0..<2 {
                clip.scroll(to: NSPoint(x: 0, y: document.bounds.height - clip.bounds.height + bottomInset))
                scroll.reflectScrolledClipView(clip)
                try await Task.sleep(for: .milliseconds(150))
            }
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertGreaterThan(clip.bounds.minY, distance)
            let startOffset = document.bounds.height - clip.bounds.maxY
            XCTAssertEqual(startOffset, -bottomInset, accuracy: 2)
            if replay == nil { XCTAssertEqual(hasVisibleCard(in: document), content != .text) }
            table?.refreshVisibility()
            let before = loaded()
            try XCTSkipUnless(!capture || window.occlusionState.contains(.visible), "Keep the scroll benchmark window uncovered.")
            let driver = ScrollDriver(scroll, startOffset: startOffset, distance: distance)
            let link = window.displayLink(target: driver, selector: #selector(ScrollDriver.tick))
            defer { link.invalidate() }
            link.add(to: .main, forMode: .common)
            let deadline = ContinuousClock.now + .seconds(6)
            while !driver.finished {
                try await Task.sleep(for: .milliseconds(100))
                try XCTSkipIf(capture && (probe.suspended || !window.occlusionState.contains(.visible)),
                              "Scroll capture interrupted. Keep the desktop unlocked and test window uncovered.")
                guard ContinuousClock.now < deadline else { XCTFail("Scroll driver timed out"); return [] }
            }
            // Let the capture queue drain. Filter by display time, not callback arrival time.
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(driver.travel, distance, accuracy: 2)
            let start = try XCTUnwrap(driver.ticks.first)
            let end = try XCTUnwrap(driver.ticks.last)
            let frames = probe.scrollFrames(from: start, through: end)
            let endOffset = document.bounds.height - clip.bounds.maxY
            driver.sampleOffset(endOffset)
            let moved = endOffset - startOffset
            if replay != nil && renderer == .lazy {
                // Variable-height rows change the estimated distance to the bottom.
                // Check input above, report the correction and reject a truncated pass.
                XCTAssertGreaterThan(moved, 0.75 * distance)
            } else if content == .wide && pass == "first" {
                // A 16:9 card settles at 75% of the 4:3 placeholder height.
                // The input is fixed, but the content beneath the viewport can shrink.
                XCTAssertGreaterThanOrEqual(moved, 0.75 * distance)
            } else {
                XCTAssertEqual(moved, distance, accuracy: 2)
            }
            let images = frames.filter(\.showsPreview).count
            let new = loaded() - before
            if capture {
                let first = try XCTUnwrap(frames.first)
                let last = try XCTUnwrap(frames.last)
                XCTAssertGreaterThan(CMClockMakeHostTimeFromSystemUnits(last.time - first.time).seconds, ScrollDriver.duration * 0.9,
                                     "Incomplete capture during scroll")
            }
            if renderer == .tiles {
                XCTAssertEqual(new, 0)
                // A mixed fixture can have no images in the scrolled portion.
                if capture && files.count >= 8 { XCTAssertGreaterThan(images, 0, "Missing generated previews on static tiles") }
            } else if renderer == .empty {
                XCTAssertEqual(loaded(), 0)
            } else if replay != nil {
                if pass == "repeat" { XCTAssertEqual(new, 0) }
                if pass == "first" { crossedPreview = new > 0 }
                if capture && crossedPreview { XCTAssertGreaterThan(images, 0, "No image reached the test window") }
                if files.count >= 8 {
                    if pass == "first" { XCTAssertGreaterThan(new, 1) }
                    if renderer == .native { XCTAssertGreaterThan(table?.shown.count ?? 0, 1) }
                }
                if let table { XCTAssertGreaterThan(table.reused, 0) }
            } else if content == .standard || content == .wide || content == .wideSized {
                if capture { XCTAssertGreaterThan(images, 0) }
                if pass == "first" { XCTAssertGreaterThan(new, 4) }
                else { XCTAssertEqual(new, 0) }
            } else {
                XCTAssertEqual(images, 0)
                XCTAssertEqual(loaded(), 0)
            }
            let cpu = driver.cpuIntervals.sorted()
            let worst = try XCTUnwrap(cpu.last)
            let cost = String(format: "cpuP95=%.1f cpuP99=%.1f cpuMax=%.1f", cpu[(cpu.count * 95 - 1) / 100],
                              cpu[(cpu.count * 99 - 1) / 100], worst)
            let display = capture ? " imageFrames=\(images) frames=\(frames.count) display \(metrics(frames.map(\.time)))" : ""
            let extra = replay == nil ? content.rawValue :
                "openMS=\(openMS) openMB=\(openDelta) deltaMB=\(footprintMB() - initialMB) made=\(table?.created ?? 0) reuse=\(table?.reused ?? 0) shown=\(table?.shown.count ?? 0) before=\(before)"
            results.append("\(extra) \(pass) hz=\(window.screen?.maximumFramesPerSecond ?? 0) mainCPUms=\(driver.mainCPUms) \(cost) " +
                           "visible=\(window.occlusionState.contains(.visible)) moved=\(moved) maxCorrection=\(driver.largestCorrection) " +
                           "new=\(new) ticks=\(driver.ticks.count)\(display) main \(metrics(driver.ticks))")
        }
        return results
    }

    private func transcript(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > 1000 { return scroll }
        return view.subviews.lazy.compactMap { self.transcript(in: $0) }.first
    }

    private func hasVisibleCard(in view: NSView) -> Bool {
        if let card = view as? AttachmentSourceView { return !card.visibleSourceRect.isEmpty }
        return view.subviews.contains { hasVisibleCard(in: $0) }
    }

    private func metrics(_ times: [UInt64]) -> String {
        let gaps = zip(times, times.dropFirst()).map { CMClockMakeHostTimeFromSystemUnits($1 - $0).seconds * 1000 }.sorted()
        guard let worst = gaps.last else { return "no frames" }
        let p95 = gaps[Int(ceil(Double(gaps.count) * 0.95)) - 1]
        return String(format: "median=%.1f p95=%.1f max=%.1f >25=%d >50=%d", gaps[gaps.count / 2], p95, worst,
                      gaps.filter { $0 > 25 }.count, gaps.filter { $0 > 50 }.count)
    }
}
#endif

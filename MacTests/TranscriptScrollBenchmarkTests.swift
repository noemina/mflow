#if MFLOW_TRANSCRIPT_BENCHMARK
import AppKit
import CoreMedia
import ImageIO
import SwiftUI
import XCTest
@testable import MFlow
@testable import MFlowCore

/// Exercise the ordinary preview transfer, inspection, disk cache and raster paths
/// without using the network. Each file gets its own URL and cache entry.
private final class ScrollPreviewProtocol: URLProtocol {
    static let standard = bands(height: 768)
    static let wide = bands(height: 576)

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
        let data = url.deletingLastPathComponent().lastPathComponent.hasPrefix("wide") ? Self.wide : Self.standard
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
    static let distance = 5400.0
    let scroll: NSScrollView
    private(set) var ticks: [UInt64] = []
    private(set) var travel: CGFloat = 0
    private var lastOffset: CGFloat
    private(set) var largestCorrection: CGFloat = 0
    private var startCPU: UInt64 = 0
    private(set) var mainCPUms = 0
    private(set) var finished = false

    init(_ scroll: NSScrollView, startOffset: CGFloat) {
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
        if ticks.isEmpty { startCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }
        ticks.append(time)
        let elapsed = CMClockMakeHostTimeFromSystemUnits(time - ticks[0]).seconds
        let target = (Self.distance * min(1, elapsed / Self.duration)).rounded()
        let clip = scroll.contentView
        if let document = scroll.documentView { sampleOffset(document.bounds.height - clip.bounds.maxY) }
        let before = clip.bounds.origin
        clip.scroll(to: NSPoint(x: before.x, y: before.y - (target - travel)))
        let step = before.y - clip.bounds.minY
        travel += step
        lastOffset += step
        scroll.reflectScrolledClipView(clip)
        if elapsed >= Self.duration {
            mainCPUms = Int((clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - startCPU) / 1_000_000)
            link.invalidate()
            finished = true
        }
    }
}

@MainActor
final class TranscriptScrollBenchmarkTests: XCTestCase {
    private enum Content: String { case text, placeholders, standard, wide }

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

    private func measure(_ content: Content) async throws -> [String] {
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
        let posts: [MMPost] = try PresentationFixture.decode((0..<200).map { i in
            let image = content != .text && i.isMultiple(of: 3)
            let files = image ? [PresentationFixture.file("\(content.rawValue)\(i)", "sample.png")] : []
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
        let host = NSHostingController(rootView: ConversationView(store: store)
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
        try await Task.sleep(for: .milliseconds(600))
        let scroll = try XCTUnwrap(transcript(in: host.view))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertTrue(document.isFlipped)
        XCTAssertEqual(host.view.bounds.width, 1050, accuracy: 1)
        let probe = TranscriptFrameProbe(scrolling: true)
        let stream = try await probe.start(window: window)
        defer { stream.stopCapture { _ in } }
        let files = posts.flatMap(\.files)
        func loaded() -> Int { files.filter { attachments.thumbnailURL(for: $0) != nil }.count }

        var results: [String] = []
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
                clip.scroll(to: NSPoint(x: 0, y: document.bounds.height - clip.bounds.height))
                scroll.reflectScrolledClipView(clip)
                try await Task.sleep(for: .milliseconds(150))
            }
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertGreaterThan(clip.bounds.minY, ScrollDriver.distance)
            let startOffset = document.bounds.height - clip.bounds.maxY
            XCTAssertEqual(startOffset, 0, accuracy: 2)
            XCTAssertEqual(hasVisibleCard(in: document), content != .text)
            let before = loaded()
            try XCTSkipUnless(window.occlusionState.contains(.visible), "Keep the scroll benchmark window uncovered.")
            let driver = ScrollDriver(scroll, startOffset: startOffset)
            let link = window.displayLink(target: driver, selector: #selector(ScrollDriver.tick))
            defer { link.invalidate() }
            link.add(to: .main, forMode: .common)
            let deadline = ContinuousClock.now + .seconds(6)
            while !driver.finished {
                try await Task.sleep(for: .milliseconds(100))
                try XCTSkipIf(probe.suspended || !window.occlusionState.contains(.visible),
                              "Scroll capture interrupted. Keep the desktop unlocked and test window uncovered.")
                guard ContinuousClock.now < deadline else { XCTFail("Scroll driver timed out"); return [] }
            }
            // Let the capture queue drain. Filter by display time, not callback arrival time.
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(driver.travel, ScrollDriver.distance, accuracy: 2)
            let start = try XCTUnwrap(driver.ticks.first)
            let end = try XCTUnwrap(driver.ticks.last)
            let frames = probe.scrollFrames(from: start, through: end)
            let endOffset = document.bounds.height - clip.bounds.maxY
            driver.sampleOffset(endOffset)
            let moved = endOffset - startOffset
            if content == .wide && pass == "first" {
                // A 16:9 card settles at 75% of the 4:3 placeholder height.
                // The input is fixed, but the content beneath the viewport can shrink.
                XCTAssertGreaterThanOrEqual(moved, 0.75 * ScrollDriver.distance)
            } else {
                XCTAssertEqual(moved, ScrollDriver.distance, accuracy: 2)
            }
            let images = frames.filter(\.showsPreview).count
            let new = loaded() - before
            let first = try XCTUnwrap(frames.first)
            let last = try XCTUnwrap(frames.last)
            XCTAssertGreaterThan(CMClockMakeHostTimeFromSystemUnits(last.time - first.time).seconds, ScrollDriver.duration * 0.9,
                                 "Incomplete capture during scroll")
            if content == .standard || content == .wide {
                XCTAssertGreaterThan(images, 0)
                if pass == "first" { XCTAssertGreaterThan(new, 4) }
                else { XCTAssertEqual(new, 0) }
            } else {
                XCTAssertEqual(images, 0)
                XCTAssertEqual(loaded(), 0)
            }
            results.append("\(content.rawValue) \(pass) hz=\(window.screen?.maximumFramesPerSecond ?? 0) mainCPUms=\(driver.mainCPUms) " +
                           "moved=\(moved) maxCorrection=\(driver.largestCorrection) " +
                           "new=\(new) imageFrames=\(images) ticks=\(driver.ticks.count) frames=\(frames.count) " +
                           "display \(metrics(frames.map(\.time))) main \(metrics(driver.ticks))")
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

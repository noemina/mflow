#if MFLOW_TRANSCRIPT_BENCHMARK
import AppKit
import ScreenCaptureKit
import Synchronization

/// Inspect only the synthetic test window. Keep the first WindowServer timestamp
/// for each alternating last-row marker. No image data leaves the callback.
final class TranscriptFrameProbe: NSObject, SCStreamOutput, Sendable {
    private let latest = Mutex<(dm: Bool, time: UInt64)?>(nil)

    private let paused = Mutex(false)
    var suspended: Bool { paused.withLock { $0 } }

    @MainActor
    func start(window: NSWindow) async throws -> SCStream {
        let content = try await SCShareableContent.currentProcess
        guard let target = content.windows.first(where: { $0.windowID == window.windowNumber }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width)
        config.height = Int(window.frame.height)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let stream = SCStream(filter: .init(desktopIndependentWindow: target), configuration: config, delegate: nil)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "MFlow.test.frames"))
        try await stream.startCapture()
        return stream
    }

    func elapsed(dm: Bool, since start: UInt64) -> Double? {
        guard let frame = latest.withLock({ $0 }), frame.dm == dm, frame.time >= start else { return nil }
        return CMClockMakeHostTimeFromSystemUnits(frame.time - start).seconds * 1000
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first,
              let rawStatus = info[.status] as? Int, let status = SCFrameStatus(rawValue: rawStatus) else { return }
        paused.withLock { $0 = status == .suspended }
        guard status == .complete || status == .started,
              let time = info[.displayTime] as? UInt64,
              let buffer = sampleBuffer.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        var cyan = 0, magenta = 0
        for y in stride(from: height / 2, to: height, by: 2) {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: width / 3, to: width, by: 2) where row[4 * x] > 210 {
                let green = row[4 * x + 1], red = row[4 * x + 2]
                if red > 210 && green < 115 { magenta += 1 }
                if green > 210 && red < 140 { cyan += 1 }
            }
        }
        // Reject tiny patches of color and any transition frame with both markers.
        guard (cyan >= 20) != (magenta >= 20) else { return }
        let dm = magenta > cyan
        latest.withLock { if $0?.dm != dm { $0 = (dm, time) } }
    }
}
#endif

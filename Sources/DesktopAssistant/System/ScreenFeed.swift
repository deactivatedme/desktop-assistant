import AssistantCore
import CoreMedia
import ScreenCaptureKit
import VideoToolbox

/// A live view of the screen while a task runs. macOS delivers a frame whenever something changes, so the latest
/// picture is always at hand and changes are noticed as they happen. Frames stay in memory.
final class ScreenFeed: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "desktop-assistant.screen-feed", qos: .userInteractive)
    private var stream: SCStream?
    private var frame: CVPixelBuffer?
    private var grid: ScreenGrid?
    private var version = 0
    private var changedAt = ContinuousClock.now
    private var isLive = false

    struct State {
        let grid: ScreenGrid?
        let version: Int
        let changedAt: ContinuousClock.Instant
        let isLive: Bool
    }

    var state: State { lock.withLock { State(grid: grid, version: version, changedAt: changedAt, isLive: isLive && frame != nil) } }

    nonisolated(nonsending) func start(filter: SCContentFilter, size: CGSize) async throws {
        await stop()
        let configuration = SCStreamConfiguration()
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.queueDepth = 4
        // The real pointer is the user's, so it would only mislead the model.
        configuration.showsCursor = false
        configuration.captureResolution = .best
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        lock.withLock {
            self.stream = stream
            isLive = true
        }
    }

    nonisolated(nonsending) func update(filter: SCContentFilter) async throws {
        guard let stream = lock.withLock({ stream }) else { return }
        try await stream.updateContentFilter(filter)
    }

    func stop() async {
        let old = lock.withLock {
            defer { (stream, frame, grid, isLive) = (nil, nil, nil, false) }
            return stream
        }
        try? await old?.stopCapture()
    }

    /// The current picture and the map of what it shows, taken together.
    func snapshot() -> (image: CGImage, grid: ScreenGrid)? {
        guard let (frame, grid) = lock.withLock({ frame.flatMap { frame in grid.map { (frame, $0) } } }) else { return nil }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(frame, options: nil, imageOut: &image)
        return image.map { ($0, grid) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let buffer = sample.imageBuffer,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              (info[.status] as? Int).flatMap(SCFrameStatus.init) == .complete else { return }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let new = ScreenGrid(bgra: base, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer), bytesPerRow: CVPixelBufferGetBytesPerRow(buffer))
        lock.withLock {
            guard self.stream == nil || self.stream === stream else { return }
            if grid.map({ new.differs(from: $0) }) ?? true { changedAt = .now }
            frame = buffer
            grid = new
            version += 1
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { if self.stream === stream { (self.stream, frame, grid, isLive) = (nil, nil, nil, false) } }
    }
}

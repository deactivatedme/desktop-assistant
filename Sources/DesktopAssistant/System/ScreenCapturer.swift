import AppKit
import AssistantCore
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Provides pictures of one display without the assistant's own windows, and keeps watching it during a task.
/// Falls back to single captures whenever the live feed isn't available.
actor ScreenCapturer {
    /// What to look at: a display, plus the assistant's drawings if there are any.
    struct Subject: Equatable {
        let display: CGDirectDisplayID
        let drawings: CGWindowID?
    }

    /// Matches the display's points on most Macs, which keeps text legible without slowing the upload.
    private static let maxLongEdge: CGFloat = 1440

    private let feed = ScreenFeed()
    private var isWatching = false
    private var feedSubject: Subject?
    private var cached: (subject: Subject, filter: SCContentFilter)?
    /// What the model last saw, for noticing anything that changed since.
    private var seen: ScreenGrid?

    static var isAllowed: Bool { CGPreflightScreenCaptureAccess() }

    // MARK: Watching

    var isLive: Bool { isWatching && feed.state.isLive }

    func beginWatching(_ subject: Subject) async {
        isWatching = true
        seen = nil
        await follow(subject)
    }

    func endWatching() async {
        isWatching = false
        feedSubject = nil
        seen = nil
        await feed.stop()
    }

    /// Points the feed at the right display and drawings. Returns false if only single captures are possible.
    @discardableResult
    private func follow(_ subject: Subject) async -> Bool {
        guard isWatching, Self.isAllowed else { return false }
        if feedSubject == subject, feed.state.isLive { return true }
        do {
            let before = feed.state.version, isRunning = feed.state.isLive
            let filter = try await filter(for: subject)
            if isRunning, feedSubject?.display == subject.display {
                try await feed.update(filter: filter)
            } else {
                try await feed.start(filter: filter, size: size(of: subject.display))
            }
            feedSubject = subject
            // The first frame with the new contents usually arrives within a few refreshes.
            for _ in 0..<30 where feed.state.version == before || !feed.state.isLive { try await Task.sleep(for: .milliseconds(10)) }
            return feed.state.isLive
        } catch {
            feedSubject = nil
            cached = nil
            return false
        }
    }

    /// Waits for the effect of an action started at `start` to appear and finish.
    func settle(_ subject: Subject, since start: ContinuousClock.Instant, limit: Duration) async {
        guard await follow(subject) else { return await settleWithoutFeed(subject, limit: limit) }
        let now = ContinuousClock.now
        while !Task.isCancelled {
            let state = feed.state, elapsed = now.duration(to: .now)
            guard state.isLive, elapsed < limit else { return }
            // Give a click up to 0.35 s to show any effect, then return as soon as the screen has been still briefly.
            let hasReacted = state.changedAt > start
            if hasReacted ? state.changedAt.duration(to: .now) > .milliseconds(110) : start.duration(to: .now) > .milliseconds(350) { return }
            try? await Task.sleep(for: .milliseconds(12))
        }
    }

    /// Returns true once `region` differs from what the model last saw and has settled.
    func watch(_ subject: Subject, region: CGRect?, limit: Double) async throws -> Bool {
        let bounds = CGDisplayBounds(subject.display)
        let area = region.map { CGRect(x: ($0.minX - bounds.minX) / bounds.width, y: ($0.minY - bounds.minY) / bounds.height, width: $0.width / bounds.width, height: $0.height / bounds.height) }
        guard await follow(subject), let baseline = seen ?? feed.state.grid else {
            try await Task.sleep(for: .seconds(min(limit, 2)))
            return true
        }
        let deadline = ContinuousClock.now + .seconds(limit)
        var last = feed.state.grid ?? baseline, stillSince = ContinuousClock.now, hasChanged = false
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard let grid = feed.state.grid else { return true }
            if grid.differs(from: last, in: area) { (last, stillSince) = (grid, .now) }
            hasChanged = grid.differs(from: baseline, in: area)
            if hasChanged, stillSince.duration(to: .now) > .milliseconds(250) { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return hasChanged
    }

    /// Compares a small area around a point with the model's last screenshot.
    func hasChanged(_ subject: Subject, near point: CGPoint) -> Bool {
        guard feedSubject == subject, let seen, let now = feed.state.grid else { return false }
        let bounds = CGDisplayBounds(subject.display)
        let area = CGRect(x: point.x - 45, y: point.y - 30, width: 90, height: 60).offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        let region = CGRect(x: area.minX / bounds.width, y: area.minY / bounds.height, width: area.width / bounds.width, height: area.height / bounds.height)
        // About 150 samples lie in this area. A third of them means different content, not a hover effect.
        return now.changes(from: seen, in: region) > 50
    }

    // MARK: Pictures

    func screenshot(of subject: Subject) async throws -> Screenshot {
        let bounds = CGDisplayBounds(subject.display)
        let image: CGImage
        if await follow(subject), let live = feed.snapshot() {
            (image, seen) = (live.image, live.grid)
        } else {
            image = try await capture(subject, region: nil, size: size(of: subject.display))
            seen = nil
        }
        return Screenshot(jpeg: try jpeg(image, quality: 0.68), geometry: ScreenGeometry(display: bounds, imageSize: CGSize(width: image.width, height: image.height)))
    }

    func zoom(_ subject: Subject, region: CGRect) async throws -> Data {
        let bounds = CGDisplayBounds(subject.display)
        let local = region.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        let scale = min(scale(of: subject.display), Self.maxLongEdge / max(local.width, local.height))
        return try jpeg(try await capture(subject, region: local, size: CGSize(width: (local.width * scale).rounded(.up), height: (local.height * scale).rounded(.up))), quality: 0.9)
    }

    private func size(of display: CGDirectDisplayID) -> CGSize {
        ScreenGeometry.fittedSize(for: CGDisplayBounds(display).size, scale: scale(of: display), maxLongEdge: Self.maxLongEdge)
    }

    private func scale(of display: CGDirectDisplayID) -> CGFloat {
        guard let mode = CGDisplayCopyDisplayMode(display), mode.width > 0 else { return 1 }
        return CGFloat(mode.pixelWidth) / CGFloat(mode.width)
    }

    private func settleWithoutFeed(_ subject: Subject, limit: Duration) async {
        let deadline = ContinuousClock.now + limit
        var previous: CFData?
        while ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(60))
            guard let image = try? await capture(subject, region: nil, size: CGSize(width: 160, height: 100)), let current = image.dataProvider?.data else { return }
            if let previous, previous == current { return }
            previous = current
        }
    }

    private func capture(_ subject: Subject, region: CGRect?, size: CGSize) async throws -> CGImage {
        guard Self.isAllowed else { throw ActionError("Screen Recording permission is off. Turn it on for Desktop Assistant in System Settings › Privacy & Security, then reopen the app.") }
        let configuration = SCStreamConfiguration()
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.showsCursor = false
        configuration.captureResolution = .best
        configuration.scalesToFit = true
        if let region { configuration.sourceRect = region }
        do {
            return try await SCScreenshotManager.captureImage(contentFilter: try await filter(for: subject), configuration: configuration)
        } catch {
            // Displays and Spaces can change under a cached filter.
            cached = nil
            return try await SCScreenshotManager.captureImage(contentFilter: try await filter(for: subject), configuration: configuration)
        }
    }

    private func filter(for subject: Subject) async throws -> SCContentFilter {
        if let cached, cached.subject == subject { return cached.filter }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let target = content.displays.first(where: { $0.displayID == subject.display }) else { throw ActionError("The display is no longer connected.") }
        let own = content.applications.filter { $0.processID == getpid() }
        let filter = SCContentFilter(display: target, excludingApplications: own, exceptingWindows: content.windows.filter { $0.windowID == subject.drawings })
        if !own.isEmpty { cached = (subject, filter) }
        return filter
    }

    private func jpeg(_ image: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { throw ActionError("The screenshot couldn’t be encoded.") }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ActionError("The screenshot couldn’t be encoded.") }
        return data as Data
    }
}

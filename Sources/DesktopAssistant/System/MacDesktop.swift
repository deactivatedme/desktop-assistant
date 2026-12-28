import AppKit
import AssistantCore

/// The real Mac, as seen by the agent loop.
final class MacDesktop: Desktop, @unchecked Sendable {
    let windows = WindowDriver()
    @MainActor let pointer: PointerStage
    @MainActor let sketch: SketchStage
    private let capturer = ScreenCapturer()

    /// Shorter waits for low-latency models.
    @MainActor var isQuick = false
    @MainActor private var actionStart = ContinuousClock.now
    /// Gives keyboard focus back to the controlled app and lets clicks pass through the assistant's own windows.
    /// Returns true if anything had to change.
    @MainActor var willSendInput: @MainActor (_ usesPointer: Bool) async -> Bool = { _ in false }
    @MainActor var didSendInput: @MainActor () -> Void = {}

    @MainActor init() {
        pointer = PointerStage()
        sketch = SketchStage()
    }

    private func subject() async -> ScreenCapturer.Subject { .init(display: await windows.display(), drawings: await sketch.capturedWindow) }

    /// Keeps a live view of the screen from now until `endTask`.
    func beginTask(mode: FullScreenMode) async {
        await windows.beginTask(mode: mode)
        await capturer.beginWatching(await subject())
    }

    var isWatchingLive: Bool { get async { await capturer.isLive } }
    func endTask() async { await capturer.endWatching() }

    func capture() async throws -> Screenshot { try await capturer.screenshot(of: await subject()) }
    func zoom(_ rect: CGRect) async throws -> Data { try await capturer.zoom(await subject(), region: rect) }
    func watch(_ region: CGRect?, limit: Double) async throws -> Bool { try await capturer.watch(await subject(), region: region, limit: limit) }
    func hasChanged(near point: CGPoint) async -> Bool { await capturer.hasChanged(await subject(), near: point) }

    /// Finds the display and prepares capture ahead of the first request.
    func warmUp() async { _ = try? await capture() }

    func pointerLocation() async -> CGPoint { await pointer.location }
    func context(for action: ComputerAction) async -> ActionContext { await windows.context(for: action) }
    func adoptFrontWindow() async -> String? { await windows.adoptFrontWindow() }

    func settle() async {
        await capturer.settle(await subject(), since: await actionStart, limit: await isQuick ? .milliseconds(900) : .milliseconds(1500))
    }

    @MainActor func draw(_ drawings: [Drawing], clearFirst: Bool) async {
        sketch.draw(drawings, clearFirst: clearFirst, over: FrontAppTracker.frontApp?.processIdentifier)
    }

    func perform(_ action: ComputerAction) async throws {
        guard AXIsProcessTrusted() else { throw ActionError("Accessibility permission is off. Turn it on for Desktop Assistant in System Settings › Privacy & Security.") }
        let usesPointer = switch action {
        case .click, .move, .drag, .scroll: true
        default: false
        }
        if await willSendInput(usesPointer) {
            // Let the window server apply the change first.
            try await Task.sleep(for: .milliseconds(30))
        }
        await MainActor.run { actionStart = .now }
        let input = InputDriver(stage: pointer)
        switch action {
        case .openApp(let name): try await windows.open(app: name)
        case .openURL(let url): try await windows.open(url: url)
        case .window(let command): try await windows.perform(command)
        case .click(let point, let button, let count, let modifiers):
            let target: CGPoint
            if let point { target = point } else { target = await pointer.location }
            try await input.click(at: target, button: button, count: count, modifiers: modifiers)
        case .move(let point): try await input.hover(at: point)
        case .drag(let path, let button, let modifiers): try await input.drag(along: path, button: button, modifiers: modifiers)
        case .scroll(let point, let dx, let dy, let modifiers): try await input.scroll(at: point, dx: dx, dy: dy, modifiers: modifiers)
        case .type(let text): try await input.type(text)
        case .key(let chord, let repeats): try await input.press(chord, repeats: repeats)
        case .screenshot, .zoom, .cursorPosition, .watch: break
        }
    }
}

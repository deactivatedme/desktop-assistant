import AppKit
import AssistantCore
import Observation
import SwiftUI

/// Exercises real screen capture and input against a harmless practice window in a separate process.
@MainActor
@Observable
final class ControlCheck {
    struct Result: Identifiable {
        let id = UUID()
        let name: String
        let passed: Bool
        let detail: String
    }

    private(set) var results: [Result] = []
    private(set) var isRunning = false

    func run(desktop: MacDesktop) async {
        guard !isRunning else { return }
        isRunning = true
        results = []
        defer { isRunning = false }
        let folder = FileManager.default.temporaryDirectory.appending(path: "desktop-assistant-check-\(UUID().uuidString)")
        let process = Process()
        defer {
            if process.isRunning { process.terminate() }
            try? FileManager.default.removeItem(at: folder)
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: "state.json")
            process.executableURL = Bundle.main.executableURL
            process.arguments = [PracticeWindow.argument, file.path]
            try process.run()
            guard var state = await PracticeState.wait(at: file, until: { $0.frames.count == PracticeState.Part.allCases.count }) else { return record("Open practice window", false, "it did not appear") }
            await desktop.beginTask(mode: .off)
            // Input goes to whatever is in front, so never send any unless that is the practice window.
            let practice = process.processIdentifier
            func isFront() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == practice }
            for attempt in 0..<30 where !isFront() {
                if attempt % 10 == 0 { AXUIElement.application(practice).set(kAXFrontmostAttribute, kCFBooleanTrue) }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard isFront() else { return record("Bring the practice window to the front", false, "another app stayed in front, so no input was sent") }
            // Coming forward can involve a Space transition.
            try await Task.sleep(for: .milliseconds(900))

            // If the app mistook its own input for the user's, it would pause itself on every step.
            var takeovers = 0
            let monitor = UserInputMonitor()
            monitor.onInput = { takeovers += 1 }
            monitor.start()
            desktop.pointer.show()
            defer {
                monitor.stop()
                desktop.pointer.hide()
                desktop.sketch.clear()
                desktop.didSendInput()
                Task { await desktop.endTask() }
            }

            // Round-trips through screenshot pixels, exactly as model coordinates do.
            var geometry = try await desktop.capture().geometry
            func at(_ part: PracticeState.Part, dx: CGFloat = 0) throws -> CGPoint {
                guard let frame = state.frames[part.rawValue] else { throw ActionError("The practice window has no \(part.rawValue).") }
                return geometry.modelPoint(CGPoint(x: frame.midX + dx, y: frame.midY), in: .pixels)
            }
            func perform(_ action: ComputerAction) async throws {
                guard isFront() else { throw ActionError("another app came to the front, so the test stopped") }
                try await desktop.perform(try action.resolved(in: geometry, space: .pixels))
            }
            func expect(_ name: String, _ condition: @escaping (PracticeState) -> Bool) async {
                let found = await PracticeState.wait(at: file, seconds: 3, until: condition)
                record(name, found != nil, found == nil ? "no effect was seen" : "")
                state = PracticeState.read(file) ?? state
            }

            let swatch = try await color(desktop, state.frames[PracticeState.Part.swatch.rawValue] ?? .zero)
            record("See the screen", swatch.green > 0.6 && swatch.red < 0.45 && swatch.blue < 0.6, String(format: "swatch reads %.2f, %.2f, %.2f", swatch.red, swatch.green, swatch.blue))
            let label = await desktop.context(for: try ComputerAction.click(try at(.button), button: .left, count: 1, modifiers: []).resolved(in: geometry, space: .pixels))
            record("Identify a button", label.targetLabel == "Practice button", label.targetLabel.isEmpty ? "no label" : "“\(label.targetLabel)”")

            let swatchFrame = state.frames[PracticeState.Part.swatch.rawValue] ?? .zero
            await desktop.draw([Drawing(.highlight(swatchFrame), ink: .red)], clearFirst: true)
            try await Task.sleep(for: .milliseconds(400))
            let marked = try await color(desktop, swatchFrame)
            record("Draw on the screen", marked.red > swatch.red + 0.15, String(format: "swatch reads %.2f, %.2f, %.2f", marked.red, marked.green, marked.blue))
            desktop.sketch.clear()

            let yours = InputDriver.realPointer
            try await perform(.click(try at(.button), button: .left, count: 1, modifiers: []))
            await expect("Click") { $0.clicks == 1 }
            let after = InputDriver.realPointer
            record("Leave your pointer where it was", hypot(after.x - yours.x, after.y - yours.y) < 3, "moved \(Int(hypot(after.x - yours.x, after.y - yours.y))) points")
            try await perform(.click(try at(.field), button: .left, count: 1, modifiers: []))
            try await perform(.type("Hello, wörld 👋"))
            await expect("Type") { $0.text == "Hello, wörld 👋" }
            // Something changes half a second from now; watching must notice it at once rather than sit out the limit.
            _ = try await desktop.capture()
            let watchStart = ContinuousClock.now
            let nudge = Task {
                try await Task.sleep(for: .milliseconds(500))
                try await perform(.scroll(try at(.list), dx: 0, dy: 120, modifiers: []))
            }
            let noticed = try await desktop.watch(nil, limit: 6), took = watchStart.duration(to: .now)
            try await nudge.value
            record("Notice changes at once", noticed && took < .seconds(2.5), "\(took.formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))))")
            try await perform(.click(try at(.field), button: .left, count: 1, modifiers: []))
            try await perform(.key(KeyChord(modifiers: [.command], key: "a"), repeats: 1))
            try await perform(.type("Replaced"))
            await expect("Keyboard shortcut") { $0.text == "Replaced" }
            try await perform(.scroll(try at(.list), dx: 0, dy: 300, modifiers: []))
            await expect("Scroll down") { $0.scrolled > 300 }
            try await perform(.drag([try at(.slider, dx: -(state.frames[PracticeState.Part.slider.rawValue]?.width ?? 0) / 2 + 12), try at(.slider, dx: 60)], modifiers: []))
            await expect("Drag") { $0.slider > 0.4 }

            try await perform(.window(.fullscreen))
            await expect("Enter full screen") { $0.isFullScreen }
            geometry = try await desktop.capture().geometry
            try await perform(.click(try at(.button), button: .left, count: 1, modifiers: []))
            await expect("Click in full screen") { $0.clicks == 2 }
            try await perform(.window(.exitFullscreen))
            await expect("Exit full screen") { !$0.isFullScreen }
            record("Tell its own input from yours", takeovers == 0, takeovers == 0 ? "" : "\(takeovers) events looked like yours; rerun without touching the mouse")
        } catch {
            record("Finish the test", false, error.localizedDescription)
        }
    }

    /// Checks only the live view: no mouse or keyboard input. A practice window appears briefly to give it something to notice.
    func runWatching(desktop: MacDesktop, bar: NSWindow) async {
        results = []
        let file = FileManager.default.temporaryDirectory.appending(path: "desktop-assistant-watch-\(UUID().uuidString).json"), process = Process()
        defer {
            if process.isRunning { process.terminate() }
            try? FileManager.default.removeItem(at: file)
        }
        do {
            await desktop.beginTask(mode: .off)
            var times: [Duration] = []
            for _ in 0..<10 {
                let start = ContinuousClock.now
                _ = try await desktop.capture()
                times.append(start.duration(to: .now))
            }
            func seconds(_ duration: Duration) -> String { duration.formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 2))) }
            let isLive = await desktop.isWatchingLive
            record("Live view", isLive, "typical screenshot \(seconds(times.sorted()[5]))\(isLive ? "" : ", using single captures")")
            // The same patch of screen must look identical whether or not the bar and cursor are over it.
            let top = NSScreen.screens.first?.frame.maxY ?? 0, spot = CGRect(x: bar.frame.minX, y: top - bar.frame.maxY, width: bar.frame.width, height: bar.frame.height)
            bar.orderFrontRegardless()
            desktop.pointer.show()
            desktop.pointer.place(at: CGPoint(x: spot.midX, y: spot.midY))
            try await Task.sleep(for: .milliseconds(300))
            let covered = try await pixels(desktop, spot)
            bar.orderOut(nil)
            desktop.pointer.hide()
            try await Task.sleep(for: .milliseconds(300))
            let bare = try await pixels(desktop, spot)
            bar.orderFrontRegardless()
            let difference = zip(covered, bare).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) } / max(bare.count, 1)
            record("Leave its bar and cursor out of the picture", covered.count == bare.count && difference < 4, "average difference \(difference) of 255")

            process.executableURL = Bundle.main.executableURL
            process.arguments = [PracticeWindow.argument, file.path]
            _ = try await desktop.capture()
            let start = ContinuousClock.now
            let launch = Task {
                try await Task.sleep(for: .milliseconds(500))
                try process.run()
            }
            let noticed = try await desktop.watch(nil, limit: 8), took = start.duration(to: .now)
            try await launch.value
            let isEarly = took < .seconds(0.5)
            record("Notice a change", noticed && !isEarly && took < .seconds(4), isEarly ? "something else on screen moved first, so this proves nothing; run it again" : "after \(seconds(took)), for a window opened at about 0.5 s")
        } catch {
            record("Finish the test", false, error.localizedDescription)
        }
        await desktop.endTask()
    }

    private func record(_ name: String, _ passed: Bool, _ detail: String = "") { results.append(Result(name: name, passed: passed, detail: detail)) }

    private func pixels(_ desktop: MacDesktop, _ frame: CGRect) async throws -> [UInt8] {
        guard let image = NSBitmapImageRep(data: try await desktop.zoom(frame)), let data = image.bitmapData else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: image.bytesPerRow * image.pixelsHigh))
    }

    private func color(_ desktop: MacDesktop, _ frame: CGRect) async throws -> (red: Double, green: Double, blue: Double) {
        guard let image = NSBitmapImageRep(data: try await desktop.zoom(frame.insetBy(dx: 4, dy: 4))),
              let color = image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB) else { return (0, 0, 0) }
        return (color.redComponent, color.greenComponent, color.blueComponent)
    }
}

struct PracticeState: Codable, Equatable {
    enum Part: String, CaseIterable { case button, field, list, slider, swatch }

    var frames: [String: CGRect] = [:]
    var clicks = 0
    var text = ""
    var scrolled = 0.0
    var slider = 0.0
    var isFullScreen = false

    static func read(_ file: URL) -> PracticeState? { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(PracticeState.self, from: $0) } }

    @MainActor static func wait(at file: URL, seconds: Double = 8, until condition: (PracticeState) -> Bool) async -> PracticeState? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let state = read(file), condition(state) { return state }
            try? await Task.sleep(for: .milliseconds(80))
        }
        return nil
    }
}

/// The practice window, run by a second copy of the app so it behaves like any other app.
@MainActor
enum PracticeWindow {
    static let argument = "--practice-window"
    private static var window: NSWindow?

    static func open(reportingTo file: URL) {
        let model = Model(file: file)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 420), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Practice window"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = .fullScreenPrimary
        window.contentView = NSHostingView(rootView: Content(model: model))
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification, NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { _ in
                MainActor.assumeIsolated {
                    model.state.isFullScreen = window.styleMask.contains(.fullScreen)
                    model.windowChanges += 1
                }
            }
        }
        // Never outlive the check.
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { NSApp.terminate(nil) }
    }

    @MainActor @Observable
    final class Model {
        var state = PracticeState() { didSet { if state != oldValue { try? JSONEncoder().encode(state).write(to: file, options: .atomic) } } }
        var windowChanges = 0
        private let file: URL
        init(file: URL) { self.file = file }
    }

    private struct Content: View {
        @Bindable var model: Model

        var body: some View {
            VStack(spacing: 18) {
                HStack(spacing: 18) {
                    Button("Practice button") { model.state.clicks += 1 }.controlSize(.large).reporting(.button, to: model)
                    RoundedRectangle(cornerRadius: 6).fill(Color(.sRGB, red: 0.1, green: 0.8, blue: 0.3)).frame(width: 60, height: 32).reporting(.swatch, to: model)
                }
                TextField("Practice text", text: $model.state.text).textFieldStyle(.roundedBorder).frame(width: 320).reporting(.field, to: model)
                Slider(value: $model.state.slider, in: 0...1).frame(width: 320).reporting(.slider, to: model)
                ScrollView {
                    VStack { ForEach(0..<60) { Text("Row \($0)").frame(maxWidth: .infinity) } }
                }
                .onScrollGeometryChange(for: Double.self) { $0.contentOffset.y } action: { model.state.scrolled = $1 }
                .frame(width: 320, height: 160).border(.separator).reporting(.list, to: model)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private extension View {
    /// Publishes a control's position in global display points, measured from the top left.
    func reporting(_ part: PracticeState.Part, to model: PracticeWindow.Model) -> some View {
        background(GeometryReader { proxy in
            Color.clear.onChange(of: "\(proxy.frame(in: .global)) \(model.windowChanges)", initial: true) {
                let local = proxy.frame(in: .global)
                Task { @MainActor in
                    guard let window = NSApp.windows.first(where: { $0.title == "Practice window" }), let content = window.contentView, let primary = NSScreen.screens.first else { return }
                    let flipped = NSRect(x: local.minX, y: content.isFlipped ? local.minY : content.bounds.height - local.maxY, width: local.width, height: local.height)
                    let screen = window.convertToScreen(content.convert(flipped, to: nil))
                    model.state.frames[part.rawValue] = CGRect(x: screen.minX, y: primary.frame.maxY - screen.maxY, width: screen.width, height: screen.height)
                }
            }
        })
    }
}

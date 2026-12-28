import AppKit
import AssistantCore
import SwiftUI

/// Hosts the bar. It accepts typing without making the assistant the active app, so the controlled app stays in front.
@MainActor
final class BarWindow: NSPanel {
    private let model: AppModel
    private let guides = SnapGuides()
    private var shrink: Task<Void, Never>?
    private var isDragging = false
    private var home: NSScreen?

    override var canBecomeKey: Bool { true }

    init(model: AppModel) {
        self.model = model
        super.init(contentRect: NSRect(x: 0, y: 0, width: 232, height: 40), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        level = NSWindow.Level(NSWindow.Level.statusBar.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        let host = NSHostingView(rootView: BarView(model: model))
        host.sizingOptions = []
        contentView = host
        fit(frame.size)
    }

    // MARK: Size and place

    func resize(to size: CGSize) {
        shrink?.cancel()
        // Grow at once so nothing is clipped; shrink after the animation so nothing jumps.
        fit(NSSize(width: max(size.width, frame.width), height: max(size.height, frame.height)))
        shrink = Task {
            try? await Task.sleep(for: .milliseconds(280))
            if !Task.isCancelled { fit(size) }
        }
    }

    private var area: NSRect {
        let screen = home.flatMap { home in NSScreen.screens.first { $0 == home } } ?? NSScreen.main ?? NSScreen.screens.first
        return screen?.visibleFrame ?? .zero
    }

    private func fit(_ size: NSSize) {
        guard !isDragging, size.width > 0, size.height > 0 else { return }
        setFrame(model.settings.dock.frame(for: size, in: area), display: true)
        invalidateShadow()
    }

    /// Glides to the chosen position.
    func settle() {
        let target = model.settings.dock.frame(for: frame.size, in: area)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.32
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            animator().setFrame(target, display: true)
        }
    }

    // MARK: Dragging

    /// Follows the pointer until the button is released, then snaps to the nearest of six places. A flick carries further.
    func beginDrag() {
        guard !isDragging, NSEvent.pressedMouseButtons & 1 == 1 else { return }
        isDragging = true
        shrink?.cancel()
        let start = NSEvent.mouseLocation, grip = CGSize(width: start.x - frame.minX, height: start.y - frame.minY)
        Task {
            var velocity = CGSize.zero, last = start, lastTime = CACurrentMediaTime()
            while NSEvent.pressedMouseButtons & 1 == 1 {
                let mouse = NSEvent.mouseLocation, now = CACurrentMediaTime(), elapsed = max(now - lastTime, 0.001)
                // Smoothed, so one late sample doesn't fling the bar across the screen.
                velocity.width = velocity.width * 0.7 + (mouse.x - last.x) / elapsed * 0.3
                velocity.height = velocity.height * 0.7 + (mouse.y - last.y) / elapsed * 0.3
                (last, lastTime) = (mouse, now)
                setFrameOrigin(NSPoint(x: mouse.x - grip.width, y: mouse.y - grip.height))
                home = NSScreen.screens.first { $0.frame.contains(mouse) } ?? home
                guides.show(in: area, size: CGSize(width: 232, height: 40), nearest: dock(after: velocity))
                try? await Task.sleep(for: .milliseconds(8), tolerance: .zero)
            }
            guides.hide()
            isDragging = false
            model.settings.dock = dock(after: velocity)
            settle()
        }
    }

    private func dock(after velocity: CGSize) -> BarDock {
        BarDock.nearest(to: CGPoint(x: frame.midX + velocity.width * 0.12, y: frame.midY + velocity.height * 0.12), size: frame.size, in: area)
    }

    /// Returns keyboard focus to the app being controlled.
    func releaseFocus() {
        guard isKeyWindow else { return }
        orderOut(nil)
        orderFrontRegardless()
    }

    /// Puts the cursor back at the end of what the user was typing.
    func resumeTyping() {
        makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .focusBar, object: nil)
        Task {
            try? await Task.sleep(for: .milliseconds(30))
            // Focusing a field selects its text, and the next keystroke would then erase it.
            if let editor = firstResponder as? NSTextView { editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0)) }
        }
    }

    override func cancelOperation(_ sender: Any?) { releaseFocus() }
}

/// Faint outlines of the places the bar can rest, shown while it is being dragged.
@MainActor
private final class SnapGuides {
    private let window = StageWindow(level: .statusBar)
    private var outlines: [BarDock: CALayer] = [:]

    func show(in area: CGRect, size: CGSize, nearest: BarDock) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(area) }) else { return }
        if window.frame != screen.frame { window.setFrame(screen.frame, display: false) }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        for dock in BarDock.allCases {
            let layer = outlines[dock] ?? CALayer()
            if outlines[dock] == nil {
                layer.cornerRadius = size.height / 2
                layer.cornerCurve = .continuous
                layer.borderWidth = 1.5
                window.root.addSublayer(layer)
                outlines[dock] = layer
            }
            let isNearest = dock == nearest
            layer.frame = dock.frame(for: size, in: area).offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
            layer.backgroundColor = NSColor(white: isNearest ? 1 : 0.1, alpha: isNearest ? 0.28 : 0.18).cgColor
            layer.borderColor = NSColor(white: 1, alpha: isNearest ? 0.95 : 0.4).cgColor
        }
        CATransaction.commit()
        if !window.isVisible { window.orderFrontRegardless() }
    }

    func hide() { window.orderOut(nil) }
}

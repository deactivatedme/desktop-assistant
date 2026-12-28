import AppKit
import AssistantCore

/// A transparent, click-through window covering one display. Its layers use AppKit's bottom-left coordinates;
/// `local` converts from the top-left global points used everywhere else.
@MainActor
final class StageWindow: NSWindow {
    let root = CALayer()
    private(set) var scale: CGFloat = 2

    init(level: NSWindow.Level) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .borderless, backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        self.level = level
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        animationBehavior = .none
        let view = NSView(frame: frame)
        view.layer = root
        view.wantsLayer = true
        contentView = view
    }

    /// Moves to the display containing a global point, and returns that point in the window's own coordinates.
    func cover(_ point: CGPoint) -> CGPoint {
        guard let primary = NSScreen.screens.first else { return point }
        let flipped = CGPoint(x: point.x, y: primary.frame.maxY - point.y)
        if let screen = NSScreen.screens.first(where: { $0.frame.insetBy(dx: -1, dy: -1).contains(flipped) }), screen.frame != frame {
            setFrame(screen.frame, display: false)
            scale = screen.backingScaleFactor
        }
        return local(point)
    }

    func local(_ point: CGPoint) -> CGPoint {
        let top = NSScreen.screens.first?.frame.maxY ?? frame.maxY
        return CGPoint(x: point.x - frame.minX, y: top - point.y - frame.minY)
    }

    func local(_ rect: CGRect) -> CGRect {
        let corner = local(CGPoint(x: rect.minX, y: rect.maxY))
        return CGRect(origin: corner, size: rect.size)
    }
}

/// A line of text on a rounded background.
@MainActor
final class LabelLayer: CALayer {
    private let text = CATextLayer()

    func set(_ string: String, size: CGFloat, ink: NSColor, fill: NSColor, maxWidth: CGFloat, scale: CGFloat) {
        let font = NSFont.systemFont(ofSize: size, weight: .semibold)
        let measured = (string as NSString).size(withAttributes: [.font: font])
        let width = min(ceil(measured.width) + 1, maxWidth), height = ceil(measured.height)
        if text.superlayer == nil { addSublayer(text) }
        text.string = string
        text.font = font
        text.fontSize = size
        text.foregroundColor = ink.cgColor
        text.truncationMode = .end
        text.contentsScale = scale
        text.frame = CGRect(x: size * 0.8, y: size * 0.4, width: width, height: height)
        backgroundColor = fill.cgColor
        bounds = CGRect(x: 0, y: 0, width: width + size * 1.6, height: height + size * 0.8)
        cornerRadius = bounds.height * 0.42
        cornerCurve = .continuous
        shadowColor = NSColor.black.cgColor
        shadowOpacity = 0.3
        shadowRadius = 5
        shadowOffset = CGSize(width: 0, height: -2)
    }
}

/// The assistant's own cursor. It glides on its own, so the user's pointer stays where they left it.
@MainActor
final class PointerStage {
    /// 0 is easy to follow, 1 is instant.
    var speed = 0.8
    var showsLabels = true
    private(set) var location = CGPoint.zero
    private(set) var isVisible = false

    private let window = StageWindow(level: .statusBar)
    private let cursor = CALayer()
    private let arrow = CALayer()
    private let label = LabelLayer()
    private var hideLabel: Task<Void, Never>?
    private static let blue = NSColor(srgbRed: 0.2, green: 0.47, blue: 1, alpha: 1)

    init() {
        let path = CGMutablePath()
        path.addLines(between: [CGPoint(x: 0, y: 0), CGPoint(x: 18.5, y: -7), CGPoint(x: 10, y: -10), CGPoint(x: 7, y: -18.5)])
        path.closeSubpath()
        let outline = CAShapeLayer()
        outline.path = path
        outline.fillColor = NSColor.white.cgColor
        outline.strokeColor = NSColor.white.cgColor
        outline.lineWidth = 4.5
        outline.lineJoin = .round
        outline.shadowOpacity = 0.35
        outline.shadowRadius = 4
        outline.shadowOffset = CGSize(width: 0, height: -2)
        let fill = CAShapeLayer()
        fill.path = path
        fill.fillColor = Self.blue.cgColor
        fill.strokeColor = Self.blue.cgColor
        fill.lineWidth = 1.5
        fill.lineJoin = .round
        arrow.addSublayer(outline)
        arrow.addSublayer(fill)
        cursor.addSublayer(arrow)
        label.anchorPoint = CGPoint(x: 0, y: 1)
        label.opacity = 0
        cursor.addSublayer(label)
        window.root.addSublayer(cursor)
    }

    var view: NSView { window.contentView! }

    func show() {
        guard !isVisible else { return }
        isVisible = true
        // Emerges from the user's own pointer, so it is easy to spot.
        place(at: CGEvent(source: nil)?.location ?? .zero)
        window.orderFrontRegardless()
        animate(cursor, "opacity", from: 0, to: 1, duration: 0.15)
    }

    func hide() {
        guard isVisible else { return }
        isVisible = false
        hideLabel?.cancel()
        label.opacity = 0
        window.orderOut(nil)
    }

    func glide(to target: CGPoint) async throws {
        let duration = isVisible ? PointerMotion.duration(distance: hypot(target.x - location.x, target.y - location.y), speed: speed) : 0
        let start = window.local(location)
        let end = window.cover(target)
        place(at: target)
        guard duration > 0 else { return }
        let path = CGMutablePath()
        path.move(to: start)
        path.addQuadCurve(to: end, control: PointerMotion.control(from: start, to: end))
        let motion = CAKeyframeAnimation(keyPath: "position")
        motion.path = path
        motion.duration = duration
        motion.timingFunction = CAMediaTimingFunction(controlPoints: 0.35, 0, 0.12, 1)
        cursor.add(motion, forKey: "glide")
        // Core Animation runs the motion on the render server, so it stays smooth while the app is busy.
        try await Task.sleep(for: .seconds(duration), tolerance: .zero)
    }

    /// Jumps without animation, for following a drag step by step.
    func place(at point: CGPoint) {
        location = point
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursor.removeAnimation(forKey: "glide")
        cursor.position = window.cover(point)
        CATransaction.commit()
        layoutLabel()
    }

    func press() {
        guard isVisible else { return }
        let squeeze = CAKeyframeAnimation(keyPath: "transform.scale")
        squeeze.values = [1, 0.78, 1]
        squeeze.duration = 0.2
        arrow.add(squeeze, forKey: "press")
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: CGRect(x: -13, y: -13, width: 26, height: 26), transform: nil)
        ring.fillColor = nil
        ring.strokeColor = Self.blue.cgColor
        ring.lineWidth = 2.5
        ring.opacity = 0
        ring.position = cursor.position
        window.root.insertSublayer(ring, below: cursor)
        animate(ring, "transform.scale", from: 0.3, to: 1.5, duration: 0.35)
        animate(ring, "opacity", from: 0.9, to: 0, duration: 0.35)
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            ring.removeFromSuperlayer()
        }
    }

    func say(_ text: String) {
        guard showsLabels, isVisible else { return }
        hideLabel?.cancel()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        label.set(text, size: 12, ink: .white, fill: Self.blue, maxWidth: 240, scale: window.scale)
        label.opacity = 1
        CATransaction.commit()
        layoutLabel()
        hideLabel = Task {
            try? await Task.sleep(for: .seconds(1.6))
            if !Task.isCancelled { label.opacity = 0 }
        }
    }

    /// Keeps the label on screen near the right and bottom edges.
    private func layoutLabel() {
        let size = label.bounds.size, place = window.local(location)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        label.position = CGPoint(x: place.x + 18 + size.width > window.frame.width ? -size.width - 6 : 16, y: place.y - 22 - size.height < 0 ? size.height + 6 : -20)
        CATransaction.commit()
    }

    private func animate(_ layer: CALayer, _ key: String, from: Double, to: Double, duration: TimeInterval) {
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(animation, forKey: key)
    }
}

/// Circles, arrows, highlights and notes drawn over the app the user is looking at.
@MainActor
final class SketchStage {
    var onChange: @MainActor (_ hasDrawings: Bool) -> Void = { _ in }
    private(set) var hasDrawings = false
    /// Drawings belong to the app they were made over, and step aside while another app is in front.
    private var subject: pid_t?
    private let window = StageWindow(level: NSWindow.Level(NSWindow.Level.statusBar.rawValue - 1))
    private var observer: NSObjectProtocol?

    init() {
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier, pid != getpid() else { return }
            MainActor.assumeIsolated {
                guard let self, self.hasDrawings, let subject = self.subject else { return }
                if pid == subject { self.window.orderFrontRegardless() } else { self.window.orderOut(nil) }
            }
        }
    }

    var view: NSView { window.contentView! }
    /// Lets screenshots include the drawings, so the model can check where they landed.
    var capturedWindow: CGWindowID? { hasDrawings && window.isVisible ? CGWindowID(window.windowNumber) : nil }

    func clear() {
        window.root.sublayers = nil
        window.orderOut(nil)
        guard hasDrawings else { return }
        hasDrawings = false
        onChange(false)
    }

    func draw(_ drawings: [Drawing], clearFirst: Bool, over subject: pid_t?) {
        if clearFirst { clear() }
        guard let first = drawings.first else { return }
        self.subject = subject
        _ = window.cover(first.shape.center)
        for (index, drawing) in drawings.enumerated() { add(drawing, delay: Double(index) * 0.06) }
        window.orderFrontRegardless()
        hasDrawings = true
        onChange(true)
    }

    private func add(_ drawing: Drawing, delay: TimeInterval) {
        let color = drawing.ink.color
        switch drawing.shape {
        case .ellipse(let rect):
            // Start at the top, the way a circle is drawn by hand.
            let frame = window.local(rect), path = CGMutablePath()
            path.addArc(center: .zero, radius: 1, startAngle: .pi / 2, endAngle: -1.5 * .pi, clockwise: true)
            var fit = CGAffineTransform(translationX: frame.midX, y: frame.midY).scaledBy(x: frame.width / 2, y: frame.height / 2)
            stroke(path.copy(using: &fit) ?? path, color, width: min(max(min(rect.width, rect.height) * 0.06, 3), 7), delay: delay)
        case .rectangle(let rect): stroke(CGPath(roundedRect: window.local(rect), cornerWidth: 6, cornerHeight: 6, transform: nil), color, width: 4, delay: delay)
        case .highlight(let rect):
            let layer = CALayer()
            layer.frame = window.local(rect)
            layer.backgroundColor = color.withAlphaComponent(0.42).cgColor
            window.root.addSublayer(layer)
            appear(layer, delay)
        case .path(let points):
            let path = CGMutablePath()
            path.addLines(between: points.map { window.local($0) })
            stroke(path, color, width: 5, delay: delay)
        case .arrow(let from, let to): arrow(window.local(from), window.local(to), color, delay)
        case .text(let text, let point):
            let layer = LabelLayer()
            layer.set(text, size: 15, ink: drawing.ink.needsDarkText ? .black : .white, fill: color, maxWidth: 420, scale: window.scale)
            layer.anchorPoint = CGPoint(x: 0, y: 1)
            layer.position = window.local(point)
            window.root.addSublayer(layer)
            appear(layer, delay)
        }
    }

    private func arrow(_ from: CGPoint, _ to: CGPoint, _ color: NSColor, _ delay: TimeInterval) {
        let length = hypot(to.x - from.x, to.y - from.y)
        guard length > 1 else { return }
        let unit = CGVector(dx: (to.x - from.x) / length, dy: (to.y - from.y) / length)
        let width = min(max(length * 0.05, 5), 10), head = min(width * 3.2, length * 0.6)
        let neck = CGPoint(x: to.x - unit.dx * head, y: to.y - unit.dy * head)
        let shaft = CGMutablePath()
        shaft.move(to: from)
        shaft.addLine(to: neck)
        stroke(shaft, color, width: width, delay: delay, cap: .butt)
        let tip = CGMutablePath()
        tip.addLines(between: [to, CGPoint(x: neck.x - unit.dy * head * 0.55, y: neck.y + unit.dx * head * 0.55), CGPoint(x: neck.x + unit.dy * head * 0.55, y: neck.y - unit.dx * head * 0.55)])
        tip.closeSubpath()
        let layer = CAShapeLayer()
        layer.path = tip
        layer.fillColor = color.cgColor
        window.root.addSublayer(layer)
        appear(layer, delay + 0.18)
    }

    private func stroke(_ path: CGPath, _ color: NSColor, width: CGFloat, delay: TimeInterval, cap: CAShapeLayerLineCap = .round) {
        let layer = CAShapeLayer()
        layer.path = path
        layer.fillColor = nil
        layer.strokeColor = color.cgColor
        layer.lineWidth = width
        layer.lineCap = cap
        layer.lineJoin = .round
        layer.shadowOpacity = 0.45
        layer.shadowRadius = 2.5
        layer.shadowOffset = .zero
        window.root.addSublayer(layer)
        animate(layer, "strokeEnd", duration: 0.28, delay: delay)
    }

    private func appear(_ layer: CALayer, _ delay: TimeInterval) { animate(layer, "opacity", duration: 0.15, delay: delay) }

    private func animate(_ layer: CALayer, _ key: String, duration: TimeInterval, delay: TimeInterval) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = 0
        animation.toValue = 1
        animation.duration = duration
        animation.beginTime = CACurrentMediaTime() + delay
        animation.fillMode = .backwards
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: key)
    }
}

private extension Drawing.Shape {
    var center: CGPoint {
        switch self {
        case .ellipse(let rect), .rectangle(let rect), .highlight(let rect): CGPoint(x: rect.midX, y: rect.midY)
        case .arrow(let from, _): from
        case .path(let points): points.first ?? .zero
        case .text(_, let point): point
        }
    }
}

private extension Ink {
    var color: NSColor {
        switch self {
        case .green: NSColor(srgbRed: 0.16, green: 0.78, blue: 0.35, alpha: 1)
        case .red: NSColor(srgbRed: 0.96, green: 0.26, blue: 0.24, alpha: 1)
        case .yellow: NSColor(srgbRed: 1, green: 0.82, blue: 0.1, alpha: 1)
        case .blue: NSColor(srgbRed: 0.2, green: 0.52, blue: 1, alpha: 1)
        case .orange: NSColor(srgbRed: 1, green: 0.55, blue: 0.1, alpha: 1)
        case .purple: NSColor(srgbRed: 0.68, green: 0.35, blue: 0.96, alpha: 1)
        case .white: .white
        }
    }

    var needsDarkText: Bool { self == .yellow || self == .white }
}

import AppKit
import AssistantCore

enum FullScreenMode: String, Codable, CaseIterable, Identifiable {
    case off, fill, native

    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: "Leave windows alone"
        case .fill: "Fill the screen"
        case .native: "Full screen (own Space)"
        }
    }
}

/// Remembers which app the user was in before focusing the assistant.
@MainActor
final class FrontAppTracker {
    private static var last: NSRunningApplication?
    private static var observer: NSObjectProtocol?

    static func start() {
        last = NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == getpid() ? nil : $0 }
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, app.processIdentifier != getpid() else { return }
            MainActor.assumeIsolated { last = app }
        }
    }

    /// The app the user is working in, never the assistant itself.
    static var frontApp: NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() { return front }
        return last?.isTerminated == false ? last : nil
    }
}

/// Finds, opens and resizes other apps' windows. An actor, because Accessibility calls block while the other app
/// answers and must never hold up the assistant's own interface.
actor WindowDriver {
    private(set) var mode = FullScreenMode.native

    private enum Original { case windowed, frame(CGRect) }
    private var adopted: Set<pid_t> = []
    private var changed: [(window: AXUIElement, original: Original)] = []
    /// Finder windows are transient, and these system surfaces have no ordinary window to enlarge.
    private static let neverAdopted: Set<String> = ["com.apple.finder", "com.apple.dock", "com.apple.systempreferences", "com.apple.loginwindow", "com.apple.Spotlight", "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.SecurityAgent"]

    // MARK: Finding

    private var frontApp: NSRunningApplication? { get async { await FrontAppTracker.frontApp } }

    private func focusedWindow(of app: NSRunningApplication) -> AXUIElement? {
        let element = AXUIElement.application(app.processIdentifier)
        return element.element(kAXFocusedWindowAttribute) ?? element.element(kAXMainWindowAttribute) ?? element.elements(kAXWindowsAttribute).first
    }

    /// The front app, window and tab, identified by the elements themselves.
    func workplace() async -> Workplace? {
        guard let app = await frontApp else { return nil }
        guard let window = focusedWindow(of: app) else { return Workplace(app: app.processIdentifier, window: 0) }
        let tab = selectedTab(in: window), place = Workplace(app: app.processIdentifier, window: CFHash(window), tab: tab.map { CFHash($0) } ?? 0)
        if visited.count > 40 { visited = [:] }
        visited[place] = (window, tab)
        return place
    }

    private var visited: [Workplace: (window: AXUIElement, tab: AXUIElement?)] = [:]

    /// Brings an app, window and tab back to the front after the user has been elsewhere.
    func goBack(to place: Workplace) async {
        let app = AXUIElement.application(place.app), spot = visited[place]
        if let window = spot?.window {
            window.set(kAXMainAttribute, kCFBooleanTrue)
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
        app.set(kAXFrontmostAttribute, kCFBooleanTrue)
        if let tab = spot?.tab, (tab.value(kAXValueAttribute) as? NSNumber)?.intValue != 1 { AXUIElementPerformAction(tab, kAXPressAction as CFString) }
        // Full-screen apps slide into view, which takes most of a second.
        for _ in 0..<15 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == place.app { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .milliseconds(300))
    }

    private var tabBars: [UInt: AXUIElement] = [:]

    private func selectedTab(in window: AXUIElement) -> AXUIElement? {
        func selected(_ bar: AXUIElement) -> AXUIElement? { bar.elements(kAXTabsAttribute).first { ($0.value(kAXValueAttribute) as? NSNumber)?.intValue == 1 } }
        let key = CFHash(window)
        if let bar = tabBars[key], let tab = selected(bar) { return tab }
        // Tab bars sit near the top of the window's tree. Page content is skipped, since it can be enormous.
        var level = [window], visited = 0
        for _ in 0..<7 {
            var next: [AXUIElement] = []
            for element in level {
                visited += 1
                guard visited < 200 else { return nil }
                let role = element.string(kAXRoleAttribute)
                if role == kAXTabGroupRole, let tab = selected(element) {
                    tabBars[key] = element
                    return tab
                }
                if role != "AXWebArea" { next += element.elements(kAXChildrenAttribute).prefix(40) }
            }
            level = next
        }
        return nil
    }

    /// The display showing the front window.
    func display() async -> CGDirectDisplayID {
        guard let app = await frontApp, let frame = focusedWindow(of: app)?.frame else { return CGMainDisplayID() }
        var id = CGDirectDisplayID(0), count: UInt32 = 0
        return CGGetDisplaysWithPoint(CGPoint(x: frame.midX, y: frame.midY), 1, &id, &count) == .success && count > 0 ? id : CGMainDisplayID()
    }

    /// Whichever app owns the topmost window under a point, ignoring the assistant's overlay and panel.
    private func owner(at point: CGPoint) -> NSRunningApplication? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(), (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds), frame.contains(point) else { continue }
            // Window Server and WindowManager own invisible full-screen surfaces.
            guard let app = NSRunningApplication(processIdentifier: pid), let bundle = app.bundleIdentifier, bundle != "com.apple.WindowManager" else { continue }
            return app
        }
        return nil
    }

    func context(for action: ComputerAction) async -> ActionContext {
        let pointer = CGEvent(source: nil)?.location ?? .zero
        let target: CGPoint? = switch action {
        case .click(let point, _, _, _): point ?? pointer
        case .drag(let path, _, _): path.last
        default: action.point
        }
        var candidate = target.flatMap(owner)
        if candidate == nil { candidate = await frontApp }
        guard let app = candidate else { return ActionContext() }
        let element = AXUIElement.application(app.processIdentifier)
        // Chromium and Electron apps build their accessibility tree only when asked.
        element.set("AXManualAccessibility", kCFBooleanTrue)
        var context = ActionContext(bundleID: app.bundleIdentifier ?? "", appName: app.localizedName ?? "", windowTitle: focusedWindow(of: app)?.string(kAXTitleAttribute) ?? "")
        if let target, let hit = element.hitTest(target) { (context.targetLabel, context.targetRole) = describe(hit) }
        context.focusIsSecure = element.element(kAXFocusedUIElementAttribute)?.string(kAXSubroleAttribute) == kAXSecureTextFieldSubrole
        return context
    }

    /// Text inside a button reports itself rather than the button, so look a few levels up for the control.
    private func describe(_ element: AXUIElement) -> (String, String) {
        let controls: Set<String> = [kAXButtonRole, "AXLink", kAXMenuItemRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole, kAXTextFieldRole, kAXTextAreaRole]
        func label(_ element: AXUIElement) -> String {
            element.string(kAXTitleAttribute) ?? element.string(kAXDescriptionAttribute) ?? element.string(kAXValueAttribute)
                ?? element.elements(kAXChildrenAttribute).prefix(4).lazy.compactMap { $0.string(kAXValueAttribute) ?? $0.string(kAXTitleAttribute) }.first ?? ""
        }
        var current: AXUIElement? = element
        for _ in 0..<4 {
            guard let candidate = current, let role = candidate.string(kAXRoleAttribute) else { break }
            if controls.contains(role) {
                let isText = role == kAXTextFieldRole || role == kAXTextAreaRole
                return (isText ? candidate.string(kAXDescriptionAttribute) ?? "" : label(candidate), role)
            }
            current = candidate.element(kAXParentAttribute)
        }
        return (label(element), element.string(kAXRoleAttribute) ?? "")
    }

    // MARK: Opening

    func open(app name: String) async throws {
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        let running = NSWorkspace.shared.runningApplications.first { $0.activationPolicy == .regular && ($0.localizedName?.lowercased() == wanted || $0.bundleIdentifier?.lowercased() == wanted) }
        guard let url = running?.bundleURL ?? locate(wanted) ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) else {
            throw ActionError("No app named “\(name)” was found. Try Spotlight (CMD+SPACE) or a different name.")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        try await waitForWindow(of: app)
    }

    func open(url: URL) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        try await waitForWindow(of: try await NSWorkspace.shared.open(url, configuration: configuration))
    }

    private func locate(_ name: String) -> URL? {
        let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities", NSHomeDirectory() + "/Applications", "/System/Library/CoreServices"]
        let apps = folders.flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".app") }.map { URL(fileURLWithPath: folder).appending(path: $0) }
        }
        func title(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent.lowercased() }
        // "Chrome" should find "Google Chrome"; the shortest match is the closest one.
        return apps.first { title($0) == name } ?? apps.filter { title($0).split(separator: " ").contains(name[...]) }.min { title($0).count < title($1).count }
    }

    private func waitForWindow(of app: NSRunningApplication) async throws {
        for attempt in 0..<40 {
            let isFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
            if isFront, focusedWindow(of: app) != nil { return }
            // macOS may decline activation requested by a background app; Accessibility can still raise it.
            if !isFront, attempt % 10 == 5 { AXUIElement.application(app.processIdentifier).set(kAXFrontmostAttribute, kCFBooleanTrue) }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: Sizing

    func beginTask(mode: FullScreenMode) {
        self.mode = mode
        adopted = []
        changed = []
        tabBars = [:]
    }

    /// Puts windows back the way they were before the task.
    func restore() async {
        for (window, original) in changed.reversed() {
            switch original {
            case .windowed: _ = try? await setFullScreen(window, false)
            case .frame(let frame): _ = window.setFrame(frame)
            }
        }
        changed = []
    }

    /// Applies the automatic preference the first time each app is used in a task.
    func adoptFrontWindow() async -> String? {
        guard mode != .off, let app = await frontApp, let bundle = app.bundleIdentifier, !Self.neverAdopted.contains(bundle), !adopted.contains(app.processIdentifier),
              let window = focusedWindow(of: app), window.string(kAXSubroleAttribute) == kAXStandardWindowSubrole else { return nil }
        adopted.insert(app.processIdentifier)
        let name = app.localizedName ?? "The app"
        guard window.bool("AXFullScreen") != true else { return nil }
        if mode == .native, let changedNow = try? await setFullScreen(window, true), changedNow {
            changed.append((window, .windowed))
            return "\(name) is now in full screen, as the user prefers."
        }
        guard let frame = window.frame, await fill(window) else { return nil }
        changed.append((window, .frame(frame)))
        return "\(name)'s window now fills the screen, as the user prefers."
    }

    func perform(_ command: WindowCommand) async throws {
        guard let app = await frontApp, let window = focusedWindow(of: app) else { throw ActionError("There is no front window.") }
        adopted.insert(app.processIdentifier)
        switch command {
        case .fullscreen, .exitFullscreen:
            guard try await setFullScreen(window, command == .fullscreen) else { throw ActionError("\(app.localizedName ?? "This app") does not allow full screen for this window.") }
        case .fill:
            guard await fill(window) else { throw ActionError("This window can’t be resized.") }
        case .minimize:
            guard window.set(kAXMinimizedAttribute, kCFBooleanTrue) else { throw ActionError("This window can’t be minimized.") }
        }
    }

    private func setFullScreen(_ window: AXUIElement, _ on: Bool) async throws -> Bool {
        if window.bool("AXFullScreen") == on { return true }
        guard window.isSettable("AXFullScreen"), window.set("AXFullScreen", on ? kCFBooleanTrue : kCFBooleanFalse) else { return false }
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(100))
            if window.bool("AXFullScreen") == on {
                // The attribute flips before the Space transition finishes.
                try await Task.sleep(for: .milliseconds(700))
                return true
            }
        }
        return false
    }

    private func fill(_ window: AXUIElement) async -> Bool {
        guard let frame = window.frame else { return false }
        let target = await MainActor.run { () -> CGRect? in
            guard let primary = NSScreen.screens.first else { return nil }
            // AppKit measures from the bottom left, Accessibility from the top left.
            func flip(_ rect: CGRect) -> CGRect { CGRect(x: rect.minX, y: primary.frame.maxY - rect.maxY, width: rect.width, height: rect.height) }
            let screen = NSScreen.screens.first { flip($0.frame).contains(CGPoint(x: frame.midX, y: frame.midY)) } ?? primary
            return flip(screen.visibleFrame)
        }
        return target.map(window.setFrame) ?? false
    }
}

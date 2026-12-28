import AppKit
import AssistantCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = AppModel()
    private var bar: BarWindow!
    private var settingsWindow: NSWindow?
    private var setupWindow: NSWindow?
    private var statusItem: NSStatusItem!
    private var hotKeys: HotKeys!
    private var returnsFocus = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        FrontAppTracker.start()
        NSApp.mainMenu = Self.editMenu()
        bar = BarWindow(model: model)
        model.showBar = { [weak self] in self?.bar.orderFrontRegardless() }
        model.hideBar = { [weak self] in self?.hideBar() }
        model.barResized = { [weak self] in self?.bar.resize(to: $0) }
        model.focusBar = { [weak self] in self?.focusBar() }
        model.releaseBar = { [weak self] in
            self?.returnsFocus = false
            self?.bar.releaseFocus()
        }
        model.dragBar = { [weak self] in self?.bar.beginDrag() }
        model.placeBar = { [weak self] in self?.bar.settle() }
        model.showSettingsWindow = { [weak self] in self?.openSettings() }
        model.showSetupWindow = { [weak self] in self?.openSetup() }
        makeStatusItem()
        hotKeys = HotKeys { [weak self] in self?.pressed($0, $1) }
        connectInput()
        model.load { [weak self] in
            guard let self, !model.isReady, !Self.isCheck else { return }
            openSetup()
        }
        bar.orderFrontRegardless()
        if Self.isCheck { runCheck() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        focusBar()
        return true
    }

    // MARK: Windows

    @objc private func focusBar() {
        bar.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .focusBar, object: nil)
    }

    private func hideBar() {
        // Work must never continue without a visible way to stop it.
        if !model.isRunning { bar.orderOut(nil) }
    }

    private func openSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
            window.title = "Settings"
            window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func openSetup() {
        if setupWindow == nil {
            let view = SetupView(model: model) { [weak self] in
                self?.setupWindow?.close()
                self?.focusBar()
            }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Set up Desktop Assistant"
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.center()
            setupWindow = window
        }
        NSApp.activate()
        setupWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: Input hand-off

    private func connectInput() {
        let ownWindows = { [weak self] in [self?.bar, self?.settingsWindow, self?.setupWindow].compactMap { $0 } }
        model.desktop.willSendInput = { [weak self] usesPointer in
            guard let self else { return false }
            var changed = false
            // Screenshots leave these windows out, so the model can't know they are there. Clicks must pass through
            // them, which also means the assistant can never press its own Allow button.
            for window in ownWindows() where window.ignoresMouseEvents != usesPointer {
                window.ignoresMouseEvents = usesPointer
                changed = changed || usesPointer
            }
            if bar.isKeyWindow {
                // The user is in the bar. Let them reach a pause in their typing, borrow the keyboard, then give it back.
                for _ in 0..<60 where bar.isKeyWindow && Date().timeIntervalSince(model.lastTyped) < 0.7 { try? await Task.sleep(for: .milliseconds(100)) }
                returnsFocus = bar.isKeyWindow
                bar.releaseFocus()
                changed = true
            }
            if NSApp.isActive {
                FrontAppTracker.frontApp?.activate(from: .current)
                changed = true
            }
            return changed
        }
        model.desktop.didSendInput = { [weak self] in
            ownWindows().filter(\.ignoresMouseEvents).forEach { $0.ignoresMouseEvents = false }
            guard let self, returnsFocus else { return }
            returnsFocus = false
            bar.resumeTyping()
        }
    }

    private func pressed(_ key: HotKeys.Key, _ isDown: Bool) {
        switch key {
        case .stop where isDown: model.stop()
        case .talk:
            if isDown {
                bar.orderFrontRegardless()
                if model.voiceMode == nil { model.setVoice(.holdToTalk) }
            } else if model.voiceMode == .holdToTalk {
                model.setVoice(nil)
            }
        case .panel where isDown:
            if bar.isVisible, bar.isKeyWindow { hideBar() } else { focusBar() }
        default: break
        }
    }

    // MARK: Menus

    private func makeStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "Desktop Assistant")
        let menu = NSMenu()
        for (title, action, key) in [("Show Bar", #selector(focusBar), ""), ("Stop", #selector(stopWork), ""), ("Settings…", #selector(showSettings), ",")] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: key).target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Desktop Assistant", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        statusItem.menu = menu
    }

    @objc private func showSettings() { model.showSettings(model.settingsTab) }
    @objc private func stopWork() { model.stop() }

    /// Menu-bar apps have no visible menus, but text fields still need these for ⌘C, ⌘V and friends.
    private static func editMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        for (title, action, key) in [("Undo", Selector(("undo:")), "z"), ("Cut", #selector(NSText.cut), "x"), ("Copy", #selector(NSText.copy), "c"), ("Paste", #selector(NSText.paste), "v"), ("Select All", #selector(NSText.selectAll), "a")] {
            edit.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        edit.addItem(withTitle: "Close", action: #selector(NSWindow.performClose), keyEquivalent: "w")
        let item = NSMenuItem()
        item.submenu = edit
        let main = NSMenu()
        main.addItem(NSMenuItem())
        main.addItem(item)
        return main
    }

    // MARK: Command line

    private static let isCheck = CommandLine.arguments.contains("--check")

    /// `--check` runs the control test and reports to standard output; `--watch-only` leaves out all input. See scripts/check.sh.
    private func runCheck() {
        Task {
            model.refreshPermissions()
            print("Screen Recording: \(model.permissions.screen ? "allowed" : "not allowed")\nAccessibility: \(model.permissions.accessibility ? "allowed" : "not allowed")")
            guard model.permissions.canWork else {
                print("RESULT: blocked – allow both permissions for Desktop Assistant, then run this again.")
                exit(2)
            }
            let check = ControlCheck()
            if CommandLine.arguments.contains("--watch-only") { await check.runWatching(desktop: model.desktop, bar: bar) } else { await check.run(desktop: model.desktop) }
            for result in check.results { print("\(result.passed ? "PASS" : "FAIL")  \(result.name)\(result.detail.isEmpty ? "" : " – \(result.detail)")") }
            let passed = check.results.allSatisfy(\.passed) && !check.results.isEmpty
            print("RESULT: \(passed ? "passed" : "failed")")
            exit(passed ? 0 : 1)
        }
    }
}

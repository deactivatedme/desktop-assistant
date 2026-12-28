import AppKit

@main
@MainActor
enum Main {
    private static var delegate: AppDelegate?

    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let arguments = CommandLine.arguments
        if arguments.contains(Permissions.statusArgument) { exit(Permissions.current.screen ? 0 : 1) }
        let app = NSApplication.shared

        if let index = arguments.firstIndex(of: PracticeWindow.argument), arguments.indices.contains(index + 1) {
            app.setActivationPolicy(.regular)
            let file = URL(fileURLWithPath: arguments[index + 1])
            DispatchQueue.main.async { PracticeWindow.open(reportingTo: file) }
            return app.run()
        }
        #if DEBUG
        if let index = arguments.firstIndex(of: "--render-ui"), arguments.indices.contains(index + 1) {
            app.setActivationPolicy(.prohibited)
            let folder = URL(fileURLWithPath: arguments[index + 1])
            UIRenderer.renderIcon(to: folder.appending(path: "AppIcon.iconset"))
            return UIRenderer.render(to: folder)
        }
        #endif
        // No Dock icon: only menu-bar apps can show their panel over other apps' full-screen windows.
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        self.delegate = delegate // NSApplication holds its delegate weakly.
        app.delegate = delegate
        app.run()
    }
}

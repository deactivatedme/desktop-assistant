#if DEBUG
import AppKit
import AssistantCore
import SwiftUI

/// Draws the interface to PNG files for review, without showing windows or needing any permission.
@MainActor
enum UIRenderer {
    static func render(to folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let history: [(AppModel.Entry.Kind, String)] = [
            (.user, "Find the cheapest nonstop flight to Lisbon next Friday and put it in a note"),
            (.step, "Opening the flight search"), (.step, "Entering Lisbon and the date"), (.step, "Creating the note"),
            (.assistant, "I compared the nonstop options and saved the cheapest to Notes. It leaves at **18:40**."),
        ]
        let bars: [(String, AppModel)] = [
            ("idle", .preview()),
            ("working", .preview(.acting, activity: "Entering Lisbon and the date")),
            ("waiting", .preview(.paused("Waiting for you"))),
            ("listening", .preview(voice: .handsFree)),
            ("approval", .preview(.approval("Click “Send” in Mail"))),
            ("reply", .preview(card: .reply(history.last!.1))),
            ("problem", .preview(card: .problem("A ChatGPT usage limit was reached. It may be your plan’s limit or the one set for this app.", .manageUsage))),
            ("history", { let model = AppModel.preview(entries: history); model.showsHistory = true; return model }()),
        ]
        for (name, model) in bars { write(BarView(model: model).padding(24), CGSize(width: 500, height: name == "history" ? 460 : 230), .light, folder, "bar-\(name)", backdrop: true) }

        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "-dark" : ""
            for tab in SettingsTab.allCases {
                let model = AppModel.preview()
                model.settingsTab = tab
                write(SettingsView(model: model), CGSize(width: 740, height: 560), scheme, folder, "settings-\(tab.rawValue)\(suffix)")
            }
            var anthropic = AppSettings()
            anthropic.provider = .anthropic
            for id in ["claude-sonnet-5", "claude-opus-5-5"] {
                anthropic.models = [ProviderKind.anthropic.rawValue: id]
                write(SettingsView(model: AppModel(settings: anthropic)), CGSize(width: 740, height: 560), scheme, folder, "settings-\(id)\(suffix)")
            }
            write(SetupView(model: .preview(permissions: Permissions(screen: true))), SetupView.size, scheme, folder, "setup\(suffix)")
        }
        renderStages(to: folder)
    }

    /// Draws a sample board with the assistant's cursor and drawings, positioned by the same code the model uses.
    private static func renderStages(to folder: URL) {
        let board = CGRect(x: 60, y: 60, width: 480, height: 480), size = NSScreen.screens.first?.frame.size ?? CGSize(width: 1440, height: 900)
        let sketch = SketchStage(), pointer = PointerStage()
        let request: JSONValue = ["shapes": [
            ["type": "chess", "x": 60, "y": 60, "width": 480, "height": 480, "orientation": "white", "highlights": ["f7"], "arrows": ["c4f7"], "color": "green"],
            ["type": "chess", "x": 60, "y": 60, "width": 480, "height": 480, "circles": ["e8", "g4"], "color": "red"],
            ["type": "text", "x": 580, "y": 90, "text": "Bxf7+ wins a pawn", "color": "yellow"],
            ["type": "circle", "x": 680, "y": 240, "radius": 60, "color": "blue"],
            ["type": "path", "points": .array((0...40).map { ["x": .double(580 + Double($0) * 5), "y": .double(400 + 30 * sin(Double($0) / 4))] }), "color": "purple"],
        ]]
        guard let drawings = try? Drawing.shapes(from: request) else { return }
        sketch.draw(drawings, clearFirst: true, over: nil)
        pointer.show()
        pointer.place(at: CGPoint(x: 720, y: 470))
        pointer.say("Click")
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor(white: 0.93, alpha: 1).setFill()
            CGRect(origin: .zero, size: size).fill()
            for square in 0..<64 {
                let file = square % 8, row = square / 8
                ((file + row) % 2 == 0 ? NSColor(srgbRed: 0.93, green: 0.93, blue: 0.82, alpha: 1) : NSColor(srgbRed: 0.46, green: 0.59, blue: 0.34, alpha: 1)).setFill()
                CGRect(x: board.minX + CGFloat(file) * 60, y: board.minY + CGFloat(row) * 60, width: 60, height: 60).fill()
            }
            return true
        }
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1700, pixelsHigh: 1200, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.current = context
        let canvas = context.cgContext
        canvas.scaleBy(x: 2, y: 2)
        canvas.translateBy(x: 0, y: 600 - size.height)
        image.draw(in: CGRect(origin: .zero, size: size))
        for view in [sketch.view, pointer.view] { view.layer?.render(in: canvas) }
        try? rep.representation(using: .png, properties: [:])?.write(to: folder.appending(path: "stages.png"))
        pointer.hide()
        sketch.clear()
    }

    /// Draws the app icon at every size `iconutil` expects.
    static func renderIcon(to folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let side = CGFloat(points * scale)
                let icon = RoundedRectangle(cornerRadius: side * 0.185, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.16, green: 0.42, blue: 0.98), Color(red: 0.05, green: 0.17, blue: 0.55)], startPoint: .top, endPoint: .bottom))
                    .overlay(Image(systemName: "cursorarrow.rays").resizable().scaledToFit().foregroundStyle(.white).padding(side * 0.17))
                    .padding(side * 0.095).frame(width: side, height: side)
                guard let image = ImageRenderer(content: icon).cgImage else { continue }
                let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: folder.appending(path: name))
            }
        }
    }

    private static func write(_ view: some View, _ size: CGSize, _ scheme: ColorScheme, _ folder: URL, _ name: String, backdrop: Bool = false) {
        let background = backdrop ? AnyShapeStyle(LinearGradient(colors: [Color(red: 0.93, green: 0.9, blue: 0.85), Color(red: 0.62, green: 0.72, blue: 0.86)], startPoint: .topLeading, endPoint: .bottomTrailing)) : AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(background).environment(\.colorScheme, scheme))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = host.appearance
        window.contentView = host
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        host.layoutSubtreeIfNeeded()
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: image)
        try? image.representation(using: .png, properties: [:])?.write(to: folder.appending(path: name + ".png"))
    }
}
#endif

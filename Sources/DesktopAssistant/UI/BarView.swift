import AssistantCore
import SwiftUI

extension Notification.Name {
    static let focusBar = Notification.Name("focusBar")
}

/// The small bar at the top of the screen: type or speak here, and watch what the assistant is doing.
struct BarView: View {
    @Bindable var model: AppModel
    @State private var text = ""
    @State private var isHovering = false
    @FocusState private var isTyping: Bool

    private var isExpanded: Bool { isTyping || !text.isEmpty || model.isRunning || model.voiceMode != nil || model.card != nil }

    var body: some View {
        Group {
            if #available(macOS 26, *) {
                GlassEffectContainer(spacing: 8) { column }
            } else {
                column
            }
        }
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { model.barResized($0) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: Alignment(horizontal: dock.isLeft ? .leading : dock.isRight ? .trailing : .center, vertical: dock.isBottom ? .bottom : .top))
        .environment(\.colorScheme, .dark)
        .tint(.white)
        .animation(.snappy(duration: 0.22), value: isExpanded)
        .animation(.snappy(duration: 0.22), value: model.card)
        .onReceive(NotificationCenter.default.publisher(for: .focusBar)) { _ in isTyping = true }
        .onChange(of: isTyping) { if isTyping { model.warmUp() } }
        .onChange(of: text) { model.lastTyped = Date() }
    }

    private var column: some View {
        VStack(alignment: dock.isLeft ? .leading : dock.isRight ? .trailing : .center, spacing: 8) {
            // At the bottom of the screen everything opens upward.
            if !dock.isBottom { bar }
            if let card = model.card {
                CardView(model: model, card: card).transition(.opacity.combined(with: .offset(y: dock.isBottom ? 6 : -6)))
            } else if isTyping, !model.isRunning {
                options.transition(.opacity)
            }
            if dock.isBottom { bar }
        }
    }

    private var dock: BarDock { model.settings.dock }

    /// Only starts the drag. The window then follows the pointer itself, because it moves out from under the gesture.
    private var drag: some Gesture { DragGesture(minimumDistance: 4).onChanged { _ in model.dragBar() } }

    // MARK: Bar

    private var bar: some View {
        HStack(alignment: .center, spacing: 10) {
            if model.isRunning { ActivityOrb(isActive: !model.isPaused) } else { LogoMark() }
            field
            trailing
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        .frame(width: isExpanded ? 460 : 240)
        .frame(minHeight: 42)
        .liquidSurface(cornerRadius: 21)
        .contentShape(Rectangle())
        .gesture(drag)
        .onHover { isHovering = $0 }
        .contextMenu { MainMenu(model: model) }
    }

    private var field: some View {
        TextField("", text: $text, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: 14))
            .foregroundStyle(.white)
            .lineLimit(1...5)
            .focused($isTyping)
            .onSubmit(send)
            .accessibilityLabel(model.statusText)
            .overlay(alignment: .leading) {
                if text.isEmpty {
                    Text(model.statusText)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white.opacity(model.isRunning || !model.heard.isEmpty ? 0.92 : 0.62))
                        .lineLimit(1)
                        .truncationMode(model.heard.isEmpty ? .tail : .head)
                        .contentTransition(.opacity)
                        .animation(.easeOut(duration: 0.15), value: model.statusText)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
            .overlay {
                // Until it is being typed in, the field is also a handle for dragging the bar.
                if !isTyping {
                    Color.clear.contentShape(Rectangle()).onTapGesture { model.focusBar() }.gesture(drag).accessibilityHidden(true)
                }
            }
    }

    @ViewBuilder private var trailing: some View {
        HStack(spacing: 4) {
            if !text.isEmpty {
                Button("Send", systemImage: "arrow.up", action: send).buttonStyle(RoundIconButtonStyle(isFilled: true))
            } else {
                if model.hasDrawings { Button("Clear drawings", systemImage: "eraser") { model.clearDrawings() }.help("Clear drawings") }
                if isHovering, !model.isRunning {
                    Menu { MainMenu(model: model) } label: { Image(systemName: "ellipsis").font(.system(size: 14, weight: .medium)) }
                        .menuStyle(.button).buttonStyle(RoundIconButtonStyle()).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("Options")
                }
                if model.voiceMode == nil {
                    Button("Talk", systemImage: "mic") { model.setVoice(.handsFree) }.help("Talk hands-free, or hold \(HotKeys.Key.talk.label)")
                } else {
                    Button { model.setVoice(nil) } label: { Waveform() }.accessibilityLabel("Stop listening").help("Stop listening")
                }
                if model.isRunning {
                    if model.isPaused { Button("Continue", systemImage: "play.fill") { model.togglePause() }.help("Continue") }
                    Button("Stop", systemImage: "stop.fill") { model.stop() }.buttonStyle(RoundIconButtonStyle(isFilled: true)).help("Stop (Esc)")
                }
            }
        }
        .buttonStyle(RoundIconButtonStyle())
    }

    private func send() {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        model.submit(text)
        text = ""
        isTyping = false
    }

    // MARK: Options

    private var options: some View {
        HStack(spacing: 8) {
            Menu { ModelMenu(model: model) } label: { chip(model.model.name, icon: "cpu") }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            Menu { SpeedMenu(model: model) } label: { chip(model.speed.title, icon: model.speed == .ultrafast ? "bolt.fill" : model.speed == .fast ? "bolt" : "gauge.with.dots.needle.33percent") }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            Spacer()
            if model.settings.provider == .chatGPTPlan, model.isConnected {
                Link("Manage usage", destination: ChatGPTAuth.usageSettingsURL)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                    .chip()
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.white.opacity(0.9))
        .padding(.horizontal, 6)
        .frame(width: 460, height: 36)
        .liquidSurface(cornerRadius: 18)
    }

    private func chip(_ title: String, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 10, weight: .semibold))
            Text(title).lineLimit(1)
        }
        .chip()
    }
}

struct ModelMenu: View {
    @Bindable var model: AppModel

    var body: some View {
        ForEach(model.models) { item in
            Toggle(item.name, isOn: Binding(get: { model.modelID == item.id }, set: { if $0 { model.modelID = item.id } }))
        }
        Divider()
        Button("Providers and Accounts…") { model.showSettings(.model) }
    }
}

struct SpeedMenu: View {
    @Bindable var model: AppModel

    var body: some View {
        ForEach(SpeedTier.allCases) { tier in
            if model.model.supports(tier) {
                Toggle(tier.title, isOn: Binding(get: { model.speed == tier }, set: { if $0 { model.choose(tier) } }))
            } else if let other = model.alternative(for: tier) {
                Button("\(tier.title) (switches to \(other.name))") { model.choose(tier) }
            }
        }
    }
}

struct MainMenu: View {
    @Bindable var model: AppModel

    var body: some View {
        Menu("Model: \(model.model.name)") { ModelMenu(model: model) }
        Menu("Speed: \(model.speed.title)") { SpeedMenu(model: model) }
        Divider()
        Button("Clear Drawings") { model.clearDrawings() }.disabled(!model.hasDrawings)
        Button("Custom Instructions…") { model.showSettings(.instructions) }
        Button("Show Conversation") { model.showsHistory = true }.disabled(model.entries.isEmpty)
        Button("New Conversation") { model.newConversation() }.disabled(model.entries.isEmpty || model.isRunning)
        Divider()
        Picker("Bar Position", selection: Binding(get: { model.settings.dock }, set: { model.moveBar(to: $0) })) { ForEach(BarDock.allCases) { Text($0.title).tag($0) } }
        Button("Settings…") { model.showSettings(model.settingsTab) }
        Button("Hide Bar") { model.hideBar() }.disabled(model.isRunning)
        Button("Quit") { NSApp.terminate(nil) }
    }
}

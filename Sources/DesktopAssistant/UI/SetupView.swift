import AssistantCore
import SwiftUI

/// First-run window. Each row ticks itself off as soon as macOS or OpenAI confirms it.
struct SetupView: View {
    static let size = CGSize(width: 500, height: 590)
    @Bindable var model: AppModel
    var close: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 84, height: 84).padding(.top, 34)
            Text("Set up Desktop Assistant").font(.system(size: 24, weight: .bold)).padding(.top, 10)
            Text("Ask for something and watch it happen on your Mac.").foregroundStyle(.secondary).padding(.top, 4)

            VStack(spacing: 0) {
                row(.init(name: "sparkles", color: .indigo, size: 32), "Connect a model", connectionDetail, isDone: model.isConnected) {
                    if model.isSigningIn {
                        Button("Cancel") { model.cancelSignIn() }
                    } else {
                        Button("Continue with ChatGPT") { model.signIn() }
                    }
                }
                divider
                row(.init(name: "rectangle.dashed.badge.record", color: .blue, size: 32), "See your screen", "Screen Recording", isDone: model.permissions.screen) {
                    Button("Allow…") { model.requestScreen() }
                }
                divider
                row(.init(name: "cursorarrow.click.2", color: .green, size: 32), "Click and type for you", "Accessibility", isDone: model.permissions.accessibility) {
                    Button("Allow…") { model.requestAccessibility() }
                }
                divider
                row(.init(name: "waveform", color: .pink, size: 32), "Hear you", "Optional. Microphone and speech", isDone: model.permissions.voice) {
                    Button("Allow…") { model.requestVoice() }
                }
            }
            .background(.quinary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 28)
            .padding(.top, 24)

            footer.padding(.horizontal, 28).padding(.top, 14)
            Spacer(minLength: 0)
            HStack {
                Button("Use an API key instead…") { model.showSettings(.model) }.buttonStyle(.link)
                Spacer()
                Button("Start", action: close).controlSize(.large).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!model.isReady)
            }
            .padding(24)
        }
        .frame(width: Self.size.width, height: Self.size.height)
    }

    private var divider: some View { Divider().padding(.leading, 60) }

    private var connectionDetail: String {
        if model.isSigningIn { return "Finish signing in in your browser" }
        guard model.isConnected else { return "Uses your ChatGPT plan" }
        return model.settings.provider == .chatGPTPlan ? "\(model.account?.label ?? "ChatGPT") · \(model.model.name)" : "\(model.settings.provider.title) · \(model.model.name)"
    }

    @ViewBuilder private var footer: some View {
        if let message = model.accountMessage, !model.isSigningIn {
            Text(message).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        } else if model.needsReopen {
            HStack {
                Text("Reopen the app to use Screen Recording.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Reopen") { model.reopen() }
            }
        } else if !model.permissions.canWork {
            HStack(alignment: .firstTextBaseline) {
                Text(model.isNewBuild ? "The app was rebuilt, so macOS needs you to allow it again even if the switches look on." : "Switched on in System Settings but not ticked here?")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Reset and Ask Again") { model.resetPermissions() }
            }
        }
    }

    private func row(_ icon: IconTile, _ title: String, _ detail: String, isDone: Bool, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 14) {
            icon
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if isDone { Image(systemName: "checkmark.circle.fill").font(.system(size: 20)).foregroundStyle(.green).accessibilityLabel("Done") } else { action() }
        }
        .padding(.horizontal, 14)
        .frame(height: 60)
    }
}

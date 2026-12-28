import AssistantCore
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case model, instructions, behavior, voice, permissions

    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    var icon: (name: String, color: Color) {
        switch self {
        case .model: ("sparkles", .indigo)
        case .instructions: ("text.quote", .teal)
        case .behavior: ("cursorarrow.motionlines", .blue)
        case .voice: ("waveform", .pink)
        case .permissions: ("hand.raised.fill", .green)
        }
    }
}

/// A rounded, colored symbol like the ones in System Settings.
struct IconTile: View {
    let name: String
    let color: Color
    var size: CGFloat = 22

    var body: some View {
        Image(systemName: name)
            .font(.system(size: size * 0.52, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
    }
}

struct SettingsView: View {
    @Bindable var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(SettingsTab.allCases, selection: Binding(get: { model.settingsTab }, set: { if let tab = $0 { model.settingsTab = tab } })) { tab in
                Label { Text(tab.title) } icon: { IconTile(name: tab.icon.name, color: tab.icon.color) }.padding(.vertical, 2).tag(tab)
            }
            .navigationSplitViewColumnWidth(190)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            SettingsPage(model: model, tab: model.settingsTab).navigationTitle(model.settingsTab.title)
        }
        .frame(width: 740, height: 560)
    }
}

struct SettingsPage: View {
    @Bindable var model: AppModel
    let tab: SettingsTab

    var body: some View {
        switch tab {
        case .model: ModelSettings(model: model)
        case .instructions: InstructionSettings(model: model)
        case .behavior: BehaviorSettings(model: model)
        case .voice: VoiceSettings(model: model)
        case .permissions: PermissionsView(model: model)
        }
    }
}

private extension Text {
    func explanatory() -> some View {
        font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ModelSettings: View {
    @Bindable var model: AppModel
    @State private var key = ""
    @State private var customModel = ""

    private var provider: ProviderKind { model.settings.provider }

    var body: some View {
        Form {
            Section {
                Picker("Provider", selection: $model.settings.provider) { ForEach(ProviderKind.allCases) { Text($0.title).tag($0) } }
                if provider == .chatGPTPlan { chatGPT } else { apiKey }
            }
            Section("Model") {
                if provider == .custom {
                    TextField("Server address", text: $model.settings.customBaseURL)
                    Picker("Coordinates", selection: $model.settings.customCoordinates) {
                        Text("Screenshot pixels").tag(CoordinateSpace.pixels)
                        Text("0–1000 (Gemini, Qwen style)").tag(CoordinateSpace.normalized1000)
                    }
                }
                if !model.models.isEmpty {
                    Picker("Model", selection: Binding(get: { model.modelID }, set: { model.modelID = $0 })) {
                        ForEach(model.models) { Text($0.name).tag($0.id) }
                        if !model.models.contains(where: { $0.id == model.modelID }) { Text(model.modelID).tag(model.modelID) }
                    }
                    if let note = model.model.note { Text(note).font(.callout).foregroundStyle(.secondary) }
                }
                if provider != .chatGPTPlan {
                    TextField("Other model ID", text: $customModel, prompt: Text("Optional"))
                        .onSubmit { if !customModel.isEmpty { model.modelID = customModel; customModel = "" } }
                }
                if let message = model.modelsMessage { Label(message, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange) }
            }
            Section {
                Picker("Speed", selection: Binding(get: { model.speed }, set: { model.settings.speed = $0 })) {
                    ForEach(SpeedTier.allCases.filter(model.model.supports)) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                // A model without a faster mode still shows where to find one.
                ForEach(SpeedTier.allCases.filter { !model.model.supports($0) }) { tier in
                    if let other = model.alternative(for: tier) {
                        LabeledContent("\(tier.title) works with \(other.name)") { Button("Switch") { model.choose(tier) } }
                    }
                }
                Picker("Reasoning", selection: $model.settings.effort) { ForEach(ReasoningEffort.allCases) { Text($0.title).tag($0) } }
                    .disabled(provider == .custom || provider == .devin)
            } footer: { Text(speedNote).explanatory() }
        }
        .formStyle(.grouped)
        .alert("You’re using your ChatGPT plan", isPresented: $model.showsPlanNotice) {
            Button("Got it") {}
            Link("Manage usage", destination: ChatGPTAuth.usageSettingsURL)
        } message: {
            Text("Eligible requests in Desktop Assistant use your ChatGPT plan. You can review usage and set a limit for this app in ChatGPT settings.")
        }
    }

    private var speedNote: String {
        let name = model.model.name
        if model.model.supports(.ultrafast) {
            return provider == .chatGPTPlan
                ? "Ultrafast uses more of your plan’s allowance or credits."
                : "Ultrafast costs several times the standard API price."
        }
        if provider == .devin { return "Devin chooses its own speed and effort. Each step also passes through its agent, so expect it to be slower than a direct connection." }
        if provider == .chatGPTPlan { return model.isConnected ? "Your account doesn’t offer Ultrafast for \(name)." : "Sign in to see which speeds your plan offers." }
        return "\(name) has no Ultrafast mode." + (model.model.supports(.fast) ? (provider == .anthropic ? " Fast is up to 2.5 times quicker and costs twice as much." : " Fast is available at a higher price.") : "")
    }

    @ViewBuilder private var chatGPT: some View {
        if model.accounts.accounts.count > 1 {
            Picker("Account", selection: Binding(get: { model.accounts.activeID ?? "" }, set: { model.selectAccount($0) })) {
                ForEach(model.accounts.accounts) { Text("\($0.label) (\($0.id.suffix(4)))").tag($0.id) }
            }
        }
        if model.isSigningIn {
            LabeledContent { Button("Cancel") { model.cancelSignIn() } } label: { Label("Finish signing in in your browser", systemImage: "safari") }
        } else if let account = model.account, account.isSignedIn {
            LabeledContent {
                Button("Sign out") { model.signOut() }
            } label: {
                Text(account.label)
                Text(account.canUsePlan ? "Using ChatGPT plan" : "Plan usage not allowed")
            }
            if !account.canUsePlan { Button("Allow plan usage…") { model.signIn() } }
            HStack {
                Link("Manage usage", destination: ChatGPTAuth.usageSettingsURL)
                Spacer()
                Button("Use a different account…") { model.signIn(differentAccount: true) }.buttonStyle(.link)
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text("Use your ChatGPT plan").font(.headline)
                Text("Eligible requests use the allowance or credits in your ChatGPT plan. You sign in on OpenAI’s website, choose what to allow, and can set a limit for this app in ChatGPT settings.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Continue with ChatGPT") { model.signIn() }.buttonStyle(.borderedProminent).tint(.primary).controlSize(.large)
            }
            .padding(.vertical, 4)
        }
        if let message = model.accountMessage, !model.isSigningIn { Label(message, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange) }
    }

    @ViewBuilder private var apiKey: some View {
        if provider == .devin {
            VStack(alignment: .leading, spacing: 6) {
                Text("Uses the models in your Devin account, through the Devin CLI on this Mac. Create a personal access token in Devin under Settings › Devin API; it starts with cog_.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Link("How to create a token", destination: DevinSession.keyHelpURL)
                if DevinSession.findExecutable() == nil { Label("The Devin CLI wasn’t found on this Mac.", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange) }
            }
        }
        if model.savedKeys.contains(provider) {
            LabeledContent("API key") {
                Text("Saved in Keychain").foregroundStyle(.secondary)
                Button("Remove") { model.saveKey("", for: provider) }
            }
        } else {
            SecureField("API key", text: $key, prompt: Text(provider == .custom ? "Optional" : "Paste your key"))
                .onSubmit(saveKey)
            HStack {
                Text("Billed by the provider, separately from any ChatGPT plan.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Save key", action: saveKey).disabled(key.isEmpty)
            }
        }
    }

    private func saveKey() {
        model.saveKey(key, for: provider)
        key = ""
    }
}

struct InstructionSettings: View {
    @Bindable var model: AppModel

    private let examples = [
        ("Chess coach", "When I ask about chess, coach me. Read the position from the board on screen, draw the best move as a green arrow, circle threatened pieces in red, and explain the idea in one or two sentences."),
        ("My favorite apps", "Use Brave for web pages and Obsidian for notes."),
        ("Short answers", "Keep replies to one sentence unless I ask for more."),
        ("Teach me", "Show me where to click with drawings and explain each step. Only click for me when I ask you to."),
    ]

    var body: some View {
        Form {
            Section {
                TextEditor(text: $model.settings.instructions)
                    .font(.system(size: 13.5))
                    .scrollContentBackground(.hidden)
                    .frame(height: 300)
                    .overlay(alignment: .topLeading) {
                        if model.settings.instructions.isEmpty { Text("For example: use Brave for web pages").foregroundStyle(.tertiary).padding(.leading, 5).allowsHitTesting(false) }
                    }
                    .accessibilityLabel("Custom instructions")
                HStack {
                    Menu("Add an Example") {
                        ForEach(examples, id: \.0) { title, text in
                            Button(title) { model.settings.instructions += (model.settings.instructions.isEmpty ? "" : "\n") + text }
                        }
                    }
                    .fixedSize()
                    Spacer()
                    Button("Clear") { model.settings.instructions = "" }.disabled(model.settings.instructions.isEmpty)
                }
            } header: {
                Text("Custom instructions")
            } footer: {
                Text("Saved automatically, and sent with every request until you change them. They stay after quitting, restarting and updating the app.").explanatory()
            }
        }
        .formStyle(.grouped)
    }
}

struct BehaviorSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section {
                Picker("When using an app", selection: $model.settings.fullScreen) { ForEach(FullScreenMode.allCases) { Text($0.title).tag($0) } }
                Toggle("Put windows back afterwards", isOn: $model.settings.restoreWindows).disabled(model.settings.fullScreen == .off)
            }
            Section {
                Picker("Bar position", selection: Binding(get: { model.settings.dock }, set: { model.moveBar(to: $0) })) { ForEach(BarDock.allCases) { Text($0.title).tag($0) } }
            }
            Section {
                Slider(value: $model.settings.pointerSpeed, in: 0...1) { Text("Cursor speed") } minimumValueLabel: { Text("Slow") } maximumValueLabel: { Text("Instant") }
                Toggle("Label each action next to the cursor", isOn: $model.settings.showOverlay)
            }
            Section {
                Toggle("Wait while I’m using the Mac", isOn: $model.settings.pauseOnUserInput)
                Picker("If I switch app or tab, carry on", selection: $model.settings.takeBackAfter) {
                    Text("After 3 quiet seconds").tag(3.0)
                    Text("After 5 quiet seconds").tag(5.0)
                    Text("After 15 quiet seconds").tag(15.0)
                    Text("After a quiet minute").tag(60.0)
                    Text("Only when I come back").tag(0.0)
                }
                .disabled(!model.settings.pauseOnUserInput)
            } footer: {
                Text("Moving the pointer, scrolling and using the bar never interrupt it. If you click or type in the app it’s using, it waits a moment. If you go elsewhere, it goes back to its own window once you’ve been inactive this long.").explanatory()
            }
            Section {
                Picker("Approvals", selection: $model.settings.approvalMode) { ForEach(ApprovalMode.allCases) { Text($0.title).tag($0) } }
                Stepper("Pause after \(model.settings.stepLimit) steps", value: $model.settings.stepLimit, in: 50...1000, step: 50)
            } footer: {
                Text("Buttons that look like purchases or trials always need approval, and passwords are never typed. These checks read button labels, so they can miss things. Keep an eye on important work.")
                    .explanatory()
            }
        }
        .formStyle(.grouped)
    }
}

struct VoiceSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section {
                LabeledContent("Hold to talk", value: HotKeys.Key.talk.label)
                LabeledContent("Hands-free", value: "Microphone button in the bar")
                Toggle("Read replies aloud", isOn: $model.settings.speakReplies)
            } footer: {
                Text("Say “stop”, “pause” or “continue” at any time. Anything else you say while it works redirects it.").explanatory()
            }
            Section {
                Toggle("Allow Apple’s speech service", isOn: $model.settings.allowServerSpeech)
            } footer: {
                Text("Speech is recognized on this Mac when your language supports it. With this on, audio may be sent to Apple when it doesn’t. Audio is never sent to the model provider.").explanatory()
            }
        }
        .formStyle(.grouped)
    }
}

struct PermissionsView: View {
    @Bindable var model: AppModel
    @State private var check = ControlCheck()

    var body: some View {
        Form {
            if model.isNewBuild, !model.permissions.canWork {
                Section {
                    Label("Desktop Assistant was rebuilt, so macOS no longer recognizes its earlier permissions, even if the switches look on.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Button("Reset and ask again") { model.resetPermissions() }.buttonStyle(.borderedProminent)
                }
            }
            if model.needsReopen {
                Section { LabeledContent("Screen Recording is on. Reopen the app to use it.") { Button("Reopen") { model.reopen() } } }
            }
            Section {
                row("Screen Recording", "See what is on screen", granted: model.permissions.screen) { model.requestScreen() }
                row("Accessibility", "Click, type and resize windows", granted: model.permissions.accessibility) { model.requestAccessibility() }
                row("Microphone and speech", "Only for voice instructions", granted: model.permissions.voice) { model.requestVoice() }
                if !model.permissions.canWork, !model.isNewBuild {
                    LabeledContent("Switched on, but not recognized here?") { Button("Reset and ask again") { model.resetPermissions() } }
                }
            } footer: {
                Text("macOS asks you to confirm each one. This page updates by itself, and the app reopens once if macOS requires it. Screenshots go to the model provider you choose while a task is running, and are not saved to disk.").explanatory()
            }
            Section {
                Button(check.isRunning ? "Checking…" : "Test control on this Mac") { Task { await check.run(desktop: model.desktop) } }
                    .disabled(check.isRunning || !model.permissions.canWork)
                ForEach(check.results) { result in
                    Label(result.name + (result.detail.isEmpty ? "" : " – \(result.detail)"), systemImage: result.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(result.passed ? .green : .red)
                }
            } footer: {
                Text("Opens a practice window, then clicks, types, scrolls, drags and goes full screen in it. Nothing is sent anywhere. Leave the mouse alone until it ends.").explanatory()
            }
        }
        .formStyle(.grouped)
    }

    private func row(_ title: String, _ purpose: String, granted: Bool, action: @escaping () -> Void) -> some View {
        LabeledContent {
            if granted { Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green) } else { Button("Allow…", action: action) }
        } label: {
            Text(title)
            Text(purpose)
        }
    }
}

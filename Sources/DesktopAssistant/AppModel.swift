import AppKit
import AssistantCore
import Observation

@MainActor
@Observable
final class AppModel {
    struct Entry: Identifiable, Equatable {
        enum Kind: Equatable { case user, assistant, step, notice, error(ProviderError.Recovery) }
        let id = UUID()
        let kind: Kind
        var text: String
    }

    var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            settings.save()
            attention.takeBackAfter = takeBackAfter
            applyPointerSettings()
            if settings.provider != oldValue.provider || settings.customBaseURL != oldValue.customBaseURL { refreshModels() }
        }
    }
    private(set) var phase = AgentLoop.Phase.idle
    private(set) var entries: [Entry] = []
    private(set) var draft = ""
    private(set) var activity = ""
    private(set) var metrics: TurnMetrics?
    private(set) var permissions = Permissions()
    /// This build differs from the one that last had access, so switches in System Settings can look on without applying.
    private(set) var isNewBuild = false
    private(set) var needsReopen = false

    private(set) var accounts = ChatGPTAccounts()
    private(set) var isSigningIn = false
    private(set) var accountMessage: String?
    var showsPlanNotice = false
    private(set) var savedKeys: Set<ProviderKind> = []
    private(set) var models: [ModelInfo] = []
    private(set) var modelsMessage: String?

    private(set) var voiceMode: VoiceInput.Mode?
    private(set) var heard = ""

    /// What to show below the bar. Approvals and questions always win, because work is waiting on them.
    enum Card: Equatable { case approval(String), question(String), reply(String), problem(String, ProviderError.Recovery), history }

    var settingsTab = SettingsTab.model
    var showsHistory = false
    private var latest: Card?
    @ObservationIgnored var showBar: @MainActor () -> Void = {}
    @ObservationIgnored var hideBar: @MainActor () -> Void = {}
    @ObservationIgnored var barResized: @MainActor (CGSize) -> Void = { _ in }
    @ObservationIgnored var focusBar: @MainActor () -> Void = {}
    @ObservationIgnored var releaseBar: @MainActor () -> Void = {}
    @ObservationIgnored var lastTyped = Date.distantPast
    @ObservationIgnored var dragBar: @MainActor () -> Void = {}
    @ObservationIgnored var placeBar: @MainActor () -> Void = {}
    @ObservationIgnored var showSettingsWindow: @MainActor () -> Void = {}
    @ObservationIgnored var showSetupWindow: @MainActor () -> Void = {}
    private(set) var hasDrawings = false
    let desktop = MacDesktop()
    private let keychain = KeychainStore()
    private let voice = VoiceInput()
    private let speaker = Speaker()
    private let monitor = UserInputMonitor()
    @ObservationIgnored private lazy var auth = ChatGPTAuth(store: keychain, hostID: AppSettings.hostID) { url in await MainActor.run { NSWorkspace.shared.open(url) } }

    private var loop: AgentLoop?
    private var conversation: Conversation?
    private var signInTask: Task<Void, Never>?
    private var modelsTask: Task<Void, Never>?
    private var stopWord: Task<Void, Never>?
    private var attention = AttentionTracker()
    private var attentionTask: Task<Void, Never>?
    private var isPausedByHand = false

    /// Everything fixed at the start of a conversation. Changing any of it starts a new one.
    private struct Conversation: Equatable {
        let provider: ProviderKind, model: String, speed: SpeedTier, effort: ReasoningEffort
        let baseURL: String, coordinates: CoordinateSpace, instructions: String, account: String?
    }

    init(settings: AppSettings = .load()) {
        self.settings = settings
        models = ModelCatalog.builtIn(settings.provider)
        applyPointerSettings()
        desktop.sketch.onChange = { [weak self] in self?.hasDrawings = $0 }
        monitor.onInput = { [weak self] in self?.userActed() }
        monitor.onMove = { [weak self] in self?.attention.userMoved(at: Date()) }
        monitor.onEscapeInBar = { [weak self] in self?.releaseBar() }
        // While it waits for the user, Esc belongs to whatever they are doing.
        monitor.onEscape = { [weak self] in
            guard let self else { return }
            attention.isWaiting ? userActed() : stop()
        }
        voice.onPartial = { [weak self] in self?.heardPartial($0) }
        voice.onUtterance = { [weak self] in self?.heardUtterance($0) }
        voice.onFailure = { [weak self] in
            self?.voiceMode = nil
            self?.report($0)
        }
        speaker.onChange = { [weak self] in self?.voice.isMuted = $0 }
    }

    /// Reads saved credentials. Separate from `init` so UI previews never touch the Keychain.
    func load(whenReady: @escaping @MainActor () -> Void = {}) {
        let lastAllowed = UserDefaults.standard.string(forKey: Self.allowedBuildKey)
        isNewBuild = lastAllowed != nil && lastAllowed != Permissions.build
        refreshPermissions()
        watchPermissions()
        Task {
            await reloadAccounts()
            savedKeys = Set(ProviderKind.allCases.filter { $0.needsAPIKey && keychain.contains($0.rawValue) })
            refreshModels()
            whenReady()
        }
    }

    // MARK: Status

    var isRunning: Bool { phase != .idle }
    var account: ChatGPTAccount? { accounts.active }

    var isConnected: Bool {
        switch settings.provider {
        case .chatGPTPlan: account?.canUsePlan ?? false
        case .custom: !modelID.isEmpty
        case .devin: savedKeys.contains(.devin) && DevinSession.findExecutable() != nil
        default: savedKeys.contains(settings.provider)
        }
    }

    var modelID: String {
        get {
            // A plan account can only use what its own catalog lists; API providers also accept typed-in IDs.
            if let chosen = settings.models[settings.provider.rawValue], !chosen.isEmpty, settings.provider != .chatGPTPlan || models.contains(where: { $0.id == chosen }) { return chosen }
            return models.first { $0.id == "gpt-6.2-sol" }?.id ?? models.first?.id ?? ""
        }
        set { settings.models[settings.provider.rawValue] = newValue }
    }

    var model: ModelInfo { models.first { $0.id == modelID } ?? ModelInfo(id: modelID, name: modelID.isEmpty ? "Choose a model" : modelID) }
    var speed: SpeedTier { model.effectiveSpeed(for: settings.speed) }

    var isPaused: Bool { if case .paused = phase { true } else { false } }
    var isReady: Bool { permissions.canWork && isConnected }

    var card: Card? {
        switch phase {
        case .approval(let request): .approval(request)
        case .question(let question): .question(question)
        default: showsHistory ? .history : latest
        }
    }

    func moveBar(to dock: BarDock) {
        settings.dock = dock
        placeBar()
    }

    func dismissCard() {
        showsHistory = false
        latest = nil
    }

    /// Shown in the bar until the user types something.
    var statusText: String {
        if !heard.isEmpty { return heard }
        switch phase {
        case .idle: return voiceMode == nil ? "What should I do?" : "Listening…"
        case .thinking where !draft.isEmpty: return draft.replacingOccurrences(of: "\n", with: " ")
        case .thinking, .acting: return activity.isEmpty ? "Looking at your screen…" : activity
        case .watching: return "Watching the screen…"
        case .paused(let reason): return reason
        case .approval: return "Needs your OK"
        case .question: return "Type your answer"
        }
    }

    func showSettings(_ tab: SettingsTab) {
        settingsTab = tab
        showSettingsWindow()
    }

    // MARK: Tasks

    func submit(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        speaker.stop()
        if isRunning, let loop {
            if phase.isApproval, ["yes", "y", "ok", "okay", "allow", "sure", "go ahead", "do it"].contains(text.lowercased()) { return respond(approved: true) }
            if let command = VoiceCommand(utterance: text) { return obey(command) }
            dismissCard()
            add(.user, text)
            isPausedByHand = false
            // Written from somewhere else, the message still concerns the work, so go back to it.
            let home = attention.isWaiting ? attention.home : nil
            attention.acceptCurrentPlace(at: Date())
            Task {
                if let home { await desktop.windows.goBack(to: home) }
                loop.steer(text)
            }
            return
        }
        dismissCard()
        refreshPermissions()
        guard isReady else { return showSetupWindow() }
        add(.user, text)
        desktop.sketch.clear()
        start(text)
    }

    func clearDrawings() { desktop.sketch.clear() }

    private func applyPointerSettings() {
        desktop.pointer.speed = settings.pointerSpeed
        desktop.pointer.showsLabels = settings.showOverlay
    }

    /// Called when the user is about to ask for something, so the connection and screen capture are ready by then.
    func warmUp() {
        guard isReady, !isRunning, let loop = currentLoop() else { return }
        Task { await loop.prepare() }
        Task { await desktop.warmUp() }
    }

    /// The conversation for the current settings, started afresh when they have changed.
    private func currentLoop() -> AgentLoop? {
        let wanted = Conversation(provider: settings.provider, model: modelID, speed: speed, effort: settings.effort, baseURL: settings.customBaseURL, coordinates: settings.customCoordinates, instructions: AssistantTools.instructions(customInstructions: settings.instructions), account: account?.clientID)
        if loop == nil || conversation != wanted {
            if let old = loop {
                add(.notice, "Started a new conversation with \(model.name).")
                Task { await old.close() }
            }
            loop = nil
            do {
                loop = AgentLoop(session: try makeSession(wanted), desktop: desktop) { [weak self] in self?.handle($0) }
                conversation = wanted
            } catch {
                report(error.localizedDescription)
            }
        }
        return loop
    }

    private func start(_ text: String) {
        guard let loop = currentLoop() else { return }
        loop.options = .init(approvalMode: settings.approvalMode, maxSteps: settings.stepLimit)
        desktop.isQuick = speed == .ultrafast
        activity = ""
        phase = .thinking
        desktop.pointer.show()
        monitor.start()
        watchAttention()
        let mode = settings.fullScreen
        Task {
            await desktop.beginTask(mode: mode)
            await loop.run(text)
        }
    }

    private func makeSession(_ conversation: Conversation) throws -> any ModelSession {
        let instructions = conversation.instructions
        let keychain = keychain, provider = conversation.provider
        let apiKey: @Sendable () async throws -> String = {
            guard let key = try keychain.read(provider.rawValue).map({ String(decoding: $0, as: UTF8.self) }), !key.isEmpty else {
                if provider == .custom { return "" }
                throw ProviderError(code: "missing_key", message: "Add your \(provider.title) key in Settings.", recovery: .checkKey)
            }
            return key
        }
        switch provider {
        case .chatGPTPlan, .openAI:
            let isPlan = provider == .chatGPTPlan, auth = auth
            let planToken: @Sendable () async throws -> String = { try await auth.accessToken() }
            return ResponsesSession(
                configuration: .init(model: conversation.model, effort: conversation.effort, speed: conversation.speed, instructions: instructions, isPlan: isPlan, useWebSocket: true),
                credential: isPlan ? planToken : apiKey
            )
        case .anthropic:
            return AnthropicSession(model: conversation.model, effort: conversation.effort, speed: conversation.speed, instructions: instructions, apiKey: apiKey)
        case .gemini:
            return ChatCompletionsSession(configuration: .init(model: conversation.model, baseURL: ChatCompletionsSession.geminiBaseURL, instructions: instructions, coordinateSpace: .normalized1000, effort: conversation.effort, speed: conversation.speed), apiKey: apiKey)
        case .devin: return try Self.devinSession(model: conversation.model, instructions: instructions, apiKey: apiKey)
        case .custom:
            return ChatCompletionsSession(configuration: .init(model: conversation.model, baseURL: try Self.customURL(conversation.baseURL), instructions: instructions, coordinateSpace: conversation.coordinates), apiKey: apiKey)
        }
    }

    private static func devinSession(model: String, instructions: String, apiKey: @escaping @Sendable () async throws -> String) throws -> DevinSession {
        guard let executable = DevinSession.findExecutable() else {
            throw ProviderError(code: "devin_missing", message: "A Devin API key works through the Devin CLI, which wasn’t found on this Mac. Install it from docs.devin.ai/cli, then try again.")
        }
        let profile = URL.applicationSupportDirectory.appending(path: "Desktop Assistant/Devin")
        return DevinSession(configuration: .init(executable: executable, profile: profile, model: model, instructions: instructions), apiKey: apiKey)
    }

    /// Screenshots and keys must not cross a network unencrypted; plain HTTP is only for servers on this Mac.
    static func customURL(_ text: String) throws -> URL {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespaces)), let host = url.host(), url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)) else {
            throw ProviderError(code: "bad_url", message: "The custom server address must use https, or http on localhost.")
        }
        return url
    }

    private func handle(_ event: AgentLoop.Event) {
        switch event {
        case .phase(let phase):
            // `ended` returns the interface to idle, after cleanup.
            if phase != .idle { self.phase = phase }
            switch phase {
            case .approval, .question: showBar()
            // Kept in the conversation, so it is clear afterwards why work paused.
            case .paused(let reason): add(.notice, reason == "Paused" ? "Paused." : "Waited while you were using the Mac.")
            default: break
            }
            // Between actions the user must be able to click Stop, Allow and the rest of the bar again.
            if phase != .acting { desktop.didSendInput() }
        case .draft(let text): draft += text
        case .draftDiscarded: draft = ""
        case .message(let text):
            draft = ""
            add(.assistant, text)
        case .answer(let text):
            draft = ""
            // Finishing often repeats what was just said.
            guard entries.last(where: { $0.kind == .assistant })?.text != text else { break }
            add(.assistant, text)
            latest = .reply(text)
        case .note(let text):
            activity = text
            add(.step, text)
        case .willPerform(let action): desktop.pointer.say(action.summary)
        case .notice(let text): add(.notice, text)
        case .metrics(let metrics): self.metrics = metrics
        case .ended(let outcome): finish(outcome)
        }
    }

    private func finish(_ outcome: AgentLoop.Outcome) {
        monitor.stop()
        attentionTask?.cancel()
        desktop.pointer.hide()
        desktop.didSendInput()
        draft = ""
        activity = ""
        phase = .idle
        switch outcome {
        case .finished:
            if let reply = entries.last, reply.kind == .assistant {
                if settings.speakReplies { speaker.say(reply.text) }
            }
        case .stopped: add(.notice, "Stopped.")
        case .failed(let error):
            report(error.message, error.recovery)
            if error.recovery == .signIn { Task { await reloadAccounts() } }
        }
        Task {
            await desktop.endTask()
            if settings.restoreWindows { await desktop.windows.restore() }
        }
        showBar()
    }

    private func report(_ message: String, _ recovery: ProviderError.Recovery = .none) {
        add(.error(recovery), message)
        latest = .problem(message, recovery)
    }

    func stop() {
        speaker.stop()
        loop?.stop()
    }

    func togglePause() {
        guard let loop else { return }
        isPausedByHand = !isPaused
        attention.acceptCurrentPlace(at: Date())
        if isPaused { loop.resume() } else { loop.pause("Paused") }
    }

    func respond(approved: Bool) {
        attention.acceptCurrentPlace(at: Date())
        loop?.respond(approved: approved)
    }

    func newConversation() {
        guard !isRunning else { return }
        if let loop { Task { await loop.close() } }
        loop = nil
        conversation = nil
        entries = []
        metrics = nil
        dismissCard()
    }

    // MARK: Sharing the Mac

    private func watchAttention() {
        attention = AttentionTracker(takeBackAfter: takeBackAfter)
        isPausedByHand = false
        attentionTask?.cancel()
        attentionTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(350))
                guard sharesMac, let place = await desktop.windows.workplace(), !Task.isCancelled, sharesMac else { continue }
                follow(attention.sample(place, isActing: phase == .acting, at: Date()))
            }
        }
    }

    /// Approvals and questions already wait for the user, and a manual pause lasts until they press Continue.
    private var sharesMac: Bool { settings.pauseOnUserInput && !isPausedByHand && (phase == .thinking || phase == .acting || phase == .watching || isPaused) }

    private var takeBackAfter: TimeInterval? { settings.takeBackAfter > 0 ? settings.takeBackAfter : nil }

    private func userActed() {
        // While it only watches, the user's own clicks are often the very thing it is watching for.
        if sharesMac, phase != .watching { follow(attention.userInput(at: Date())) }
    }

    private func follow(_ decision: AttentionTracker.Decision) {
        switch decision {
        case .wait: loop?.pause("Waiting for you", gently: true)
        case .resume: loop?.resume()
        case .takeBack(let home):
            Task {
                await desktop.windows.goBack(to: home)
                loop?.resume()
            }
        case .none: break
        }
    }

    private func add(_ kind: Entry.Kind, _ text: String) {
        entries.append(Entry(kind: kind, text: text))
        if entries.count > 400 { entries.removeFirst(100) }
    }

    // MARK: Voice

    func setVoice(_ mode: VoiceInput.Mode?) {
        guard let mode else {
            voice.stop(commit: voiceMode == .holdToTalk)
            voiceMode = nil
            return
        }
        guard voiceMode == nil else { return }
        speaker.stop()
        voiceMode = mode
        Task {
            await voice.start(mode, allowsServer: settings.allowServerSpeech)
            refreshPermissions()
        }
    }

    private func heardPartial(_ text: String) {
        heard = text
        stopWord?.cancel()
        // A lone "stop" acts at once instead of waiting for the end of the utterance.
        guard isRunning, VoiceCommand(utterance: text) == .stop else { return }
        stopWord = Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { stop() }
        }
    }

    private func heardUtterance(_ text: String) {
        heard = ""
        stopWord?.cancel()
        // "Stop" with nothing running is not a request.
        if isRunning || VoiceCommand(utterance: text) != .stop { submit(text) }
    }

    private func obey(_ command: VoiceCommand) {
        switch command {
        case .stop: stop()
        case .pause: if !isPaused { togglePause() }
        case .resume: if isPaused { togglePause() }
        }
    }

    // MARK: Permissions

    private static let allowedBuildKey = "allowedBuild"
    private static let reopenedArgument = "--reopened"

    func refreshPermissions() {
        let now = Permissions.current
        if now != permissions { permissions = now }
        if now.canWork {
            needsReopen = false
            isNewBuild = false
            UserDefaults.standard.set(Permissions.build, forKey: Self.allowedBuildKey)
        }
    }

    /// Notices changes made in System Settings without the user having to come back and press anything.
    private func watchPermissions() {
        Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(permissions.canWork ? 10 : 1.5))
                refreshPermissions()
                guard permissions.accessibility, !permissions.screen, !isRunning, await Permissions.screenAllowedInNewProcess() else { continue }
                // macOS applies Screen Recording only to newly started processes.
                needsReopen = true
                // At most once automatically, so a disagreement with macOS can't become a restart loop.
                if entries.isEmpty, !isSigningIn, !CommandLine.arguments.contains(Self.reopenedArgument) { reopen() }
            }
        }
    }

    func reopen() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [Self.reopenedArgument]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            if error == nil { DispatchQueue.main.async { NSApp.terminate(nil) } }
        }
    }

    /// Clears entries left behind by an earlier build, then asks macOS again.
    func resetPermissions() {
        Task {
            let missing = permissions
            await Permissions.reset((missing.screen ? [] : [.screen]) + (missing.accessibility ? [] : [.accessibility]) + (missing.voice ? [] : [.microphone, .speech]))
            isNewBuild = false
            if !missing.accessibility { requestAccessibility() }
            if !missing.screen { requestScreen() }
        }
    }

    func requestScreen() {
        CGRequestScreenCaptureAccess()
        openPrivacySettings("Privacy_ScreenCapture")
    }

    func requestAccessibility() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    func requestVoice() {
        Task {
            if await !VoiceInput.requestPermissions() { openPrivacySettings("Privacy_Microphone") }
            refreshPermissions()
        }
    }

    private func openPrivacySettings(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    // MARK: Accounts and models

    private func reloadAccounts() async {
        do {
            accounts = try await auth.accounts()
        } catch {
            accountMessage = error.localizedDescription
        }
    }

    func signIn(differentAccount: Bool = false) {
        guard signInTask == nil else { return }
        isSigningIn = true
        accountMessage = "Finish signing in in your browser."
        signInTask = Task {
            do {
                let account = try await auth.signIn(differentAccount: differentAccount)
                accountMessage = account.canUsePlan ? nil : "Signed in, but plan usage wasn’t allowed. Sign in again to allow it, or use an API key."
                settings.provider = .chatGPTPlan
                if account.canUsePlan, !settings.acknowledgedPlanUse {
                    settings.acknowledgedPlanUse = true
                    showsPlanNotice = true
                }
            } catch is CancellationError {
                accountMessage = nil
            } catch {
                accountMessage = error.localizedDescription
            }
            await reloadAccounts()
            isSigningIn = false
            signInTask = nil
            refreshModels()
            NSApp.activate()
        }
    }

    func cancelSignIn() { signInTask?.cancel() }

    func signOut() {
        Task {
            let confirmed = try? await auth.signOut()
            accountMessage = confirmed == true ? nil : "Signed out on this Mac, but OpenAI didn’t confirm it. You can disconnect the app in ChatGPT settings."
            await reloadAccounts()
            refreshModels()
        }
    }

    func selectAccount(_ id: String) {
        Task {
            try? await auth.select(id)
            await reloadAccounts()
            refreshModels()
        }
    }

    func saveKey(_ key: String, for provider: ProviderKind) {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try keychain.write(key.isEmpty ? nil : Data(key.utf8), name: provider.rawValue)
            if key.isEmpty { savedKeys.remove(provider) } else { savedKeys.insert(provider) }
            refreshModels()
        } catch {
            modelsMessage = error.localizedDescription
        }
    }

    /// Replaces the built-in list with what this account or key can really use.
    func refreshModels() {
        modelsTask?.cancel()
        let provider = settings.provider
        models = ModelCatalog.builtIn(provider)
        modelsMessage = nil
        guard isConnected || provider == .custom else { return }
        modelsTask = Task {
            do {
                let found: [ModelInfo]
                if provider == .chatGPTPlan {
                    found = try await auth.models()
                } else if provider == .devin {
                    let keychain = keychain
                    let session = try Self.devinSession(model: "", instructions: "") { try keychain.read(provider.rawValue).map { String(decoding: $0, as: UTF8.self) } ?? "" }
                    defer { Task { await session.close() } }
                    // An account that lists nothing can still use the short names.
                    let listed = try await session.models()
                    found = listed.isEmpty ? ModelCatalog.builtIn(.devin) : listed
                } else {
                    let base: URL = switch provider {
                    case .anthropic: URL(string: "https://api.anthropic.com/v1")!
                    case .gemini: ChatCompletionsSession.geminiBaseURL
                    case .custom: try Self.customURL(settings.customBaseURL)
                    default: URL(string: "https://api.openai.com/v1")!
                    }
                    let key = try keychain.read(provider.rawValue).map { String(decoding: $0, as: UTF8.self) } ?? ""
                    var request = URLRequest(url: base.appending(path: "models"))
                    if provider == .anthropic {
                        request.url?.append(queryItems: [URLQueryItem(name: "limit", value: "1000")])
                        request.setValue(key, forHTTPHeaderField: "x-api-key")
                        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
                    } else if !key.isEmpty {
                        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                    }
                    found = ModelCatalog.available(provider, listing: try await HTTPClient().json(request))
                }
                guard !Task.isCancelled, provider == settings.provider else { return }
                models = found
                modelsMessage = found.isEmpty ? "No suitable models are available to this account." : nil
                let wanted = settings.models[provider.rawValue] ?? "gpt-6.2-sol"
                if provider == .chatGPTPlan, !found.isEmpty, !found.contains(where: { $0.id == wanted }) {
                    modelsMessage = "\(wanted) isn’t available to this account, so \(model.name) is selected."
                }
            } catch {
                guard !Task.isCancelled, provider == settings.provider else { return }
                modelsMessage = "Couldn’t load the live model list. \(error.localizedDescription)"
            }
        }
    }

    /// Another of the provider's models that offers a speed the current one lacks.
    func alternative(for tier: SpeedTier) -> ModelInfo? { model.supports(tier) ? nil : models.first { $0.supports(tier) } }

    /// Picks a speed, changing model if that is what it takes.
    func choose(_ tier: SpeedTier) {
        if let other = alternative(for: tier) { modelID = other.id }
        settings.speed = tier
    }

    #if DEBUG
    /// Sample content for rendering the interface offscreen.
    static func preview(_ phase: AgentLoop.Phase = .idle, activity: String = "", card: Card? = nil, voice: VoiceInput.Mode? = nil, permissions: Permissions = Permissions(), entries: [(Entry.Kind, String)] = []) -> AppModel {
        let model = AppModel(settings: AppSettings())
        model.phase = phase
        model.activity = activity
        model.latest = card
        model.voiceMode = voice
        model.permissions = permissions
        model.entries = entries.map { Entry(kind: $0.0, text: $0.1) }
        return model
    }
    #endif
}

private extension AgentLoop.Phase {
    var isApproval: Bool { if case .approval = self { true } else { false } }
}

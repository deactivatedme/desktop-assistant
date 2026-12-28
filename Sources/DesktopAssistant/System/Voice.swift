import AVFoundation
import Speech

/// Live dictation with Apple's Speech framework, on this Mac unless the user allows Apple's servers.
@MainActor
final class VoiceInput {
    enum Mode { case holdToTalk, handsFree }

    var onPartial: (String) -> Void = { _ in }
    var onUtterance: (String) -> Void = { _ in }
    var onFailure: (String) -> Void = { _ in }
    private(set) var mode: Mode?
    /// Ignores the microphone while the assistant itself is speaking.
    var isMuted = false { didSet { gate.isOpen = !isMuted } }

    private let engine = AVAudioEngine()
    private let gate = AudioGate()
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    /// Text from recognition sessions that ended while the talk key was still held.
    private var prefix = ""
    private var transcript = ""
    private var generation = 0
    private var isDraining = false
    private var listeningSince = Date()
    private var quickFailures = 0
    private var silence: Task<Void, Never>?
    private var allowsServer = false

    private struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    static func requestPermissions() async -> Bool {
        guard await AVCaptureDevice.requestAccess(for: .audio) else { return false }
        return await withCheckedContinuation { continuation in SFSpeechRecognizer.requestAuthorization { @Sendable in continuation.resume(returning: $0 == .authorized) } }
    }

    nonisolated static var isAllowed: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized && SFSpeechRecognizer.authorizationStatus() == .authorized }

    func start(_ mode: Mode, allowsServer: Bool) async {
        guard self.mode == nil else { return }
        if isDraining { finishUtterance(commit: true) }
        self.mode = mode
        self.allowsServer = allowsServer
        do {
            guard await Self.requestPermissions() else { throw Problem("Microphone or Speech Recognition is off for Desktop Assistant. Turn them on in System Settings › Privacy & Security.") }
            guard self.mode != nil else { return } // Released while the permission dialog was open.
            guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else { throw Problem("Speech recognition isn’t available for your language right now.") }
            guard recognizer.supportsOnDeviceRecognition || allowsServer else { throw Problem("On-device dictation isn’t available for your language. You can allow Apple’s speech service in Settings › Voice.") }
            self.recognizer = recognizer

            let input = engine.inputNode, format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw Problem("No microphone was found.") }
            input.removeTap(onBus: 0)
            // Audio arrives on a realtime thread, so this closure must not be main-actor isolated.
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable [gate] buffer, _ in gate.append(buffer) }
            engine.prepare()
            try engine.start()
            listen()
        } catch {
            stop()
            onFailure(error.localizedDescription)
        }
    }

    /// Ends dictation. With `commit`, the last words get a moment to be recognized and are then delivered.
    func stop(commit: Bool = false) {
        guard mode != nil else { return }
        mode = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        guard commit, task != nil else { return finishUtterance(commit: false) }
        isDraining = true
        gate.request?.endAudio()
        silence?.cancel()
        silence = Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            finishUtterance(commit: true)
        }
    }

    private func listen() {
        guard let recognizer, mode != nil else { return }
        generation += 1
        listeningSince = Date()
        let current = generation
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.addsPunctuation = true
        gate.request = request
        task = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, error in
            let text = result?.bestTranscription.formattedString, isFinal = result?.isFinal ?? false, failed = error != nil
            Task { @MainActor in self?.received(text, isFinal: isFinal, failed: failed, generation: current) }
        }
    }

    private func received(_ text: String?, isFinal: Bool, failed: Bool, generation: Int) {
        guard generation == self.generation, mode != nil || isDraining else { return }
        if let text, !text.isEmpty, text != transcript {
            transcript = text
            quickFailures = 0
            onPartial(prefix + text)
            if mode == .handsFree { restartSilenceTimer() }
        }
        guard isFinal || failed else { return }
        if isDraining { return finishUtterance(commit: true) }
        // Recognition sessions end on their own after silence or a minute of audio, so start another.
        if failed, Date().timeIntervalSince(listeningSince) < 1 { quickFailures += 1 }
        guard quickFailures < 5 else {
            quickFailures = 0
            stop()
            return onFailure("Dictation keeps stopping. Check that Dictation is on in System Settings › Keyboard.")
        }
        if mode == .handsFree {
            finishUtterance(commit: true)
        } else {
            prefix += transcript.isEmpty ? "" : transcript + " "
            transcript = ""
            task = nil
        }
        let restart = self.generation
        Task {
            if failed { try? await Task.sleep(for: .milliseconds(300)) }
            if restart == self.generation { listen() }
        }
    }

    private func restartSilenceTimer() {
        silence?.cancel()
        silence = Task {
            try? await Task.sleep(for: .milliseconds(1100))
            guard !Task.isCancelled else { return }
            finishUtterance(commit: true)
            listen()
        }
    }

    private func finishUtterance(commit: Bool) {
        silence?.cancel()
        isDraining = false
        generation += 1
        gate.request?.endAudio()
        gate.request = nil
        task?.cancel()
        task = nil
        let text = (prefix + transcript).trimmingCharacters(in: .whitespacesAndNewlines)
        prefix = ""
        transcript = ""
        if commit, !text.isEmpty { onUtterance(text) } else { onPartial("") }
    }
}

/// Hands audio from the realtime thread to the current recognition request.
private final class AudioGate: @unchecked Sendable {
    private let lock = NSLock()
    private var current: SFSpeechAudioBufferRecognitionRequest?
    private var open = true

    var request: SFSpeechAudioBufferRecognitionRequest? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    var isOpen: Bool {
        get { lock.withLock { open } }
        set { lock.withLock { open = newValue } }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock { if open { current?.append(buffer) } }
    }
}

@MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    var onChange: (_ speaking: Bool) -> Void = { _ in }
    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func say(_ text: String) {
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(AVSpeechUtterance(string: text))
        onChange(true)
    }

    func stop() { synthesizer.stopSpeaking(at: .immediate) }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { Task { @MainActor in onChange(false) } }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { Task { @MainActor in onChange(false) } }
}

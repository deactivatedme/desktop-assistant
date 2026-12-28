import CoreGraphics
import Foundation

/// The machine being controlled. Actions passed to these methods use global display points.
public protocol Desktop: Sendable {
    func capture() async throws -> Screenshot
    func zoom(_ rect: CGRect) async throws -> Data
    func pointerLocation() async -> CGPoint
    func context(for action: ComputerAction) async -> ActionContext
    /// Waits for the screen to change from what the model last saw and settle. Returns false if nothing changed in time.
    func watch(_ region: CGRect?, limit: Double) async throws -> Bool
    /// Whether the area around a point looks different from the last screenshot the model was given.
    func hasChanged(near point: CGPoint) async -> Bool
    /// Must throw `CancellationError` promptly when cancelled and leave no key or button held down.
    func perform(_ action: ComputerAction) async throws
    func settle() async
    /// Draws over the screen for the user, in global display points.
    func draw(_ drawings: [Drawing], clearFirst: Bool) async
    /// Applies the automatic full-screen preference to a newly used app. Returns a note for the model.
    func adoptFrontWindow() async -> String?
}

@MainActor
public final class AgentLoop {
    public enum Phase: Sendable, Equatable {
        case idle, thinking, acting, watching
        case paused(String)
        case approval(String)
        case question(String)
    }

    public enum Outcome: Sendable, Equatable {
        case finished
        case stopped
        case failed(ProviderError)
    }

    public enum Event: Sendable {
        case phase(Phase)
        case draft(String)
        case draftDiscarded
        case message(String)
        /// Words sent on their own, which may be the whole answer. Shown right away while the task goes on.
        case answer(String)
        case note(String)
        case willPerform(ComputerAction)
        case notice(String)
        case metrics(TurnMetrics)
        case ended(Outcome)
    }

    public struct Options: Sendable {
        public var approvalMode: ApprovalMode
        public var maxSteps: Int
        /// Above this many input tokens the conversation is condensed, which keeps long tasks fast.
        public var contextLimit: Int

        public init(approvalMode: ApprovalMode = .risky, maxSteps: Int = 300, contextLimit: Int = 110_000) {
            self.approvalMode = approvalMode
            self.maxSteps = maxSteps
            self.contextLimit = contextLimit
        }
    }

    public var options: Options
    public private(set) var phase = Phase.idle
    public private(set) var isRunning = false

    private let session: any ModelSession
    private let desktop: any Desktop
    private let emit: @MainActor @Sendable (Event) -> Void
    private var geometry: ScreenGeometry?

    private var stopRequested = false
    private var pauseReason: String?
    /// Set after a click was held back because its target had changed, so a busy target can't block progress for good.
    private var heldBackLastTurn = false
    private var steering: [String] = []
    private var cancelCurrent: (@Sendable () -> Void)?
    private var resumeWaiter: CheckedContinuation<Void, Never>?
    private var approvalWaiter: CheckedContinuation<Bool, Never>?
    private var answerWaiter: CheckedContinuation<String?, Never>?
    /// Results owed to the model from an interrupted turn. They must precede the next user message.
    private var carryover: [TurnInput] = []

    /// Everything the user said in this conversation, and short notes on what was done, for picking up after a reset.
    private var messages: [String] = []
    private var journal: [String] = []
    private var firstMessageOfRun = 0
    private var hasReviewed = false, hasPushedOn = false
    private var actionCount = 0

    private struct Stopped: Error {}
    static let haltedByFailure = "Not executed: an earlier computer action in this turn failed."

    public init(session: any ModelSession, desktop: any Desktop, options: Options = Options(), emit: @escaping @MainActor @Sendable (Event) -> Void) {
        self.session = session
        self.desktop = desktop
        self.options = options
        self.emit = emit
    }

    // MARK: User control

    public func stop() {
        guard isRunning else { return }
        stopRequested = true
        cancelCurrent?()
        releaseWaiters()
    }

    /// Gently means letting a request to the model finish in the background, so a brief interruption costs no time.
    public func pause(_ reason: String, gently: Bool = false) {
        guard isRunning, pauseReason == nil, !stopRequested else { return }
        // Approvals and questions already wait for the user.
        if approvalWaiter != nil || answerWaiter != nil { return }
        pauseReason = reason
        if gently, phase == .thinking || phase == .watching { return }
        cancelCurrent?()
        set(.paused(reason))
    }

    public func resume() {
        pauseReason = nil
        resumeWaiter?.resume()
        resumeWaiter = nil
    }

    public func respond(approved: Bool) {
        approvalWaiter?.resume(returning: approved)
        approvalWaiter = nil
    }

    /// Adds a message without interrupting anything: it is read together with the results of the current step.
    public func steer(_ text: String) {
        guard isRunning else { return }
        messages.append(text)
        if let answerWaiter {
            self.answerWaiter = nil
            return answerWaiter.resume(returning: text)
        }
        steering.append(text)
        respond(approved: false)
        // Watching can last minutes, so a message ends it early.
        if phase == .watching { cancelCurrent?() }
        resume()
    }

    public func close() async { await session.close() }

    /// Opens the connection early, so the first request doesn't wait for it.
    public func prepare() async { await session.prepare() }

    private func releaseWaiters() {
        respond(approved: false)
        answerWaiter?.resume(returning: nil)
        answerWaiter = nil
        resume()
    }

    // MARK: Running

    public func run(_ text: String) async {
        guard !isRunning else { return steer(text) }
        isRunning = true
        stopRequested = false
        pauseReason = nil
        steering = []
        firstMessageOfRun = messages.count
        messages.append(text)
        (hasReviewed, hasPushedOn, actionCount) = (false, false, 0)
        let outcome: Outcome
        do {
            set(.thinking)
            var pending = carryover
            carryover = []
            pending.append(.user(text: text, image: try await capture()))
            try await loop(pending)
            outcome = .finished
        } catch is Stopped {
            outcome = .stopped
        } catch is CancellationError {
            outcome = .stopped
        } catch {
            outcome = .failed(error as? ProviderError ?? ProviderError(message: error.localizedDescription))
        }
        if outcome == .stopped, !carryover.isEmpty, await session.conclude(carryover) { carryover = [] }
        isRunning = false
        set(.idle)
        emit(.ended(outcome))
    }

    private func loop(_ first: [TurnInput]) async throws {
        var pending = first
        var wordyTurns = 0, step = 0, lastRecovery = -20
        while true {
            step += 1
            guard step <= options.maxSteps else {
                carryover = pending
                throw ProviderError(code: "step_limit", message: "Paused after \(options.maxSteps) steps. Say “continue” to carry on, or raise the limit in Settings.")
            }
            try await waitWhilePaused()

            let result: TurnResult
            do {
                result = try await think(pending)
            } catch let error as CancellationError {
                emit(.draftDiscarded)
                guard stopRequested || pauseReason != nil else { throw error }
                try await waitWhilePaused()
                pending = [.user(text: "I used the computer myself for a moment. Check the current screen, go back to where you were if needed, and continue.", image: try await capture())]
                continue
            } catch let error as ProviderError where Self.isHistoryProblem(error) && step > 1 && step - lastRecovery >= 5 {
                // The provider won't accept this conversation any more, but the task itself is fine.
                lastRecovery = step
                emit(.draftDiscarded)
                emit(.notice("The provider rejected the conversation (\(error.message)). Starting a clean one and carrying on."))
                pending = try await handOff(note: nil)
                continue
            }
            try await waitWhilePaused()
            emit(.metrics(result.metrics))
            if !result.text.isEmpty {
                emit(result.toolCalls.isEmpty ? .answer(result.text) : .message(result.text))
                remember(result.text)
            }

            if result.toolCalls.isEmpty {
                wordyTurns += 1
                guard wordyTurns < 4 else { return }
                pending = userMessages() + [.user(text: "Only finish ends the task. If that fully answers or completes the request, call finish now. Otherwise take the next action now, without describing it.", image: nil)]
                continue
            }
            wordyTurns = 0
            let outcome = try await execute(result.toolCalls)
            if outcome.isFinished {
                carryover = await session.conclude(outcome.results) ? [] : outcome.results
                return
            }
            pending = outcome.results + userMessages()
            if result.metrics.inputTokens > options.contextLimit { pending = try await condense(pending) }
        }
    }

    private func think(_ input: [TurnInput]) async throws -> TurnResult {
        // Long tasks should survive a dropped connection or a busy provider. About four minutes in all.
        let delays: [Double] = [1, 3, 8, 15, 30, 60, 60, 60]
        var input = input
        for attempt in 0... {
            set(.thinking)
            do {
                return try await interruptible { [session, emit, input] in
                    try await session.send(input) { event in
                        Task { @MainActor in
                            switch event {
                            case .textDelta(let text): emit(.draft(text))
                            case .notice(let text): emit(.notice(text))
                            }
                        }
                    }
                }
            } catch let error as ProviderError where error.retryable && attempt < delays.count {
                emit(.draftDiscarded)
                if attempt == 0 || attempt == 3 { emit(.notice("\(error.message) Retrying…")) }
                input = [] // Already part of the session's history.
                try await interruptible { try await Task.sleep(for: .seconds(delays[attempt])) }
            }
        }
        fatalError("unreachable")
    }

    // MARK: Long tasks

    private static func isHistoryProblem(_ error: ProviderError) -> Bool {
        guard error.recovery == .none, !(error.code ?? "").hasPrefix("subscription_sharing"), error.code != "model_not_found" else { return false }
        // A restarted Devin remembers nothing, so it needs the same summary.
        return error.code == "devin_stopped" || error.status == 400 || error.status == 413 || error.code == "response_incomplete" || error.code == "invalid_request_error"
    }

    /// Asks the model for a handover note, then continues in a fresh conversation.
    private func condense(_ pending: [TurnInput]) async throws -> [TurnInput] {
        emit(.notice("Condensing the conversation to stay fast."))
        let request = TurnInput.user(text: "Your working memory is about to be cleared so you stay fast. Reply with text only: a handover note to yourself with everything the user wants, including anything ongoing and any targets; what is done; what you learned about this screen that is worth keeping; and the exact next step.", image: nil)
        let note = try await think(pending + [request])
        emit(.draftDiscarded)
        return try await handOff(note: note.text.isEmpty ? nil : note.text)
    }

    private func handOff(note: String?) async throws -> [TurnInput] {
        await session.reset()
        // Anything still queued is included below with the rest of the user's messages.
        steering = []
        let said = messages.suffix(20).enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        let done = journal.suffix(25).map { "- \($0)" }.joined(separator: "\n")
        let text = """
            You are partway through a task and continuing it in a fresh conversation. The current screen is attached.

            What the user has said, oldest first:
            \(said)

            What has been done recently:
            \(done.isEmpty ? "- Nothing recorded." : done)
            \(note.map { "\nYour handover note:\n\($0)\n" } ?? "")
            Continue from here.
            """
        return [.user(text: text, image: try await capture())]
    }

    private func remember(_ text: String) {
        journal.append(String(text.prefix(300)))
        if journal.count > 60 { journal.removeFirst(20) }
    }

    private func userMessages() -> [TurnInput] {
        defer { steering = [] }
        return steering.map { .user(text: "\($0)\n\n(Sent by the user while you were working. Fold it into what you are doing, and keep the rest of the request going unless this changes it.)", image: nil) }
    }

    /// Why the task shouldn't end yet, if there is a reason.
    private func objection(to status: FinishStatus) -> String? {
        if !steering.isEmpty { return "Not yet: the user has just sent another message. Read it and continue." }
        if status == .blocked {
            guard !hasPushedOn, actionCount > 0 else { return nil }
            hasPushedOn = true
            return "Before giving up, try a genuinely different approach, or use ask_user if only the user can clear this. If you should not or cannot do it at all, call finish again."
        }
        let requests = messages[firstMessageOfRun...]
        guard !hasReviewed, requests.count > 1 || actionCount >= 12 else { return nil }
        hasReviewed = true
        return "Check the current screen against everything the user asked for:\n" + requests.map { "- \($0)" }.joined(separator: "\n")
            + "\nIf any part is unfinished, or it is ongoing and its target isn't met, continue with it now. If all of it is complete, call finish again."
    }

    private func interruptible<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        if stopRequested || pauseReason != nil { throw CancellationError() }
        let task = Task { try await operation() }
        cancelCurrent = { task.cancel() }
        defer { cancelCurrent = nil }
        return try await task.value
    }

    private func waitWhilePaused() async throws {
        while let reason = pauseReason, !stopRequested {
            set(.paused(reason))
            await withCheckedContinuation { resumeWaiter = $0 }
        }
        if stopRequested { throw Stopped() }
    }

    private func capture() async throws -> Data {
        let shot = try await desktop.capture()
        geometry = shot.geometry
        return shot.jpeg
    }

    private var interruption: String? {
        if stopRequested { return "Not executed: the user pressed Stop." }
        if pauseReason != nil { return "Not executed: the user took control of the computer." }
        return nil
    }

    // MARK: Tools

    private struct Draft {
        let id: String
        var lines: [String] = []
        var images: [Data] = []
        var isError = false

        var input: TurnInput { .toolResult(callID: id, text: lines.isEmpty ? "OK" : lines.joined(separator: "\n"), images: images, isError: isError) }
    }

    /// Answers every call, because providers reject a conversation with unanswered ones.
    private func execute(_ calls: [ToolCall]) async throws -> (results: [TurnInput], isFinished: Bool) {
        var drafts: [Draft] = []
        var halt: String?, isFinished = false
        var needsScreenshot = false, changedScreen = false, isFirstAction = true, heldBack = false
        defer { heldBackLastTurn = heldBack }

        for call in calls {
            var draft = Draft(id: call.id)
            halt = halt ?? interruption
            if let halt {
                draft.lines = [halt]
                draft.isError = true
                drafts.append(draft)
                needsScreenshot = true
                continue
            }
            switch call.kind {
            case .invalid(let message):
                draft.lines = [message]
                draft.isError = true
                halt = Self.haltedByFailure
                needsScreenshot = true
            case .askUser(let question, let isConfirmation):
                draft.lines = [await ask(question, isConfirmation: isConfirmation)]
                needsScreenshot = true
            case .draw(let sketch):
                guard let geometry else { break }
                set(.acting)
                await desktop.draw(sketch.drawings.map { $0.resolved(in: geometry, space: session.coordinateSpace) }, clearFirst: sketch.clearsFirst)
                draft.lines = [sketch.drawings.isEmpty ? "Cleared your drawings." : "Drawn on the user's screen. Your drawings appear in screenshots until cleared."]
                if let message = sketch.finalMessage, call.id == calls.last?.id {
                    emit(.answer(message))
                    remember(message)
                    if let reason = objection(to: .done) { draft.lines.append(reason) } else { isFinished = true }
                }
                needsScreenshot = needsScreenshot || !isFinished
            case .finish(let status, let message):
                if let reason = objection(to: status) {
                    draft.lines = [reason]
                    needsScreenshot = true
                } else {
                    draft.lines = ["The task has ended."]
                    isFinished = true
                    if !message.isEmpty { emit(.answer(message)) }
                }
            case .computer(let actions, let note):
                if let note, !note.isEmpty {
                    emit(.note(note))
                    remember(note)
                }
                for (index, action) in actions.enumerated() {
                    if let reason = interruption {
                        draft.lines.append("\(actions.count - index) remaining action(s): \(reason)")
                        draft.isError = true
                        halt = reason
                        break
                    }
                    do {
                        // The screen kept moving while the model was thinking. Later actions expect changes; the first does not.
                        if isFirstAction, !heldBackLastTurn, case .click = action, let geometry,
                           let point = try action.resolved(in: geometry, space: session.coordinateSpace).point, await desktop.hasChanged(near: point) {
                            heldBack = true
                            throw ActionError("that spot changed on screen before the click, so nothing was clicked. Look at the new screenshot and choose again")
                        }
                        isFirstAction = false
                        try await run(action, isLast: index == actions.count - 1 && call.id == calls.last?.id, draft: &draft)
                        changedScreen = changedScreen || action.changesScreen
                        if action.changesScreen {
                            actionCount += 1
                            (hasReviewed, hasPushedOn) = (false, false)
                        }
                        needsScreenshot = needsScreenshot || action.changesScreen || action.watchesScreen || action == .screenshot
                    } catch {
                        needsScreenshot = true
                        changedScreen = changedScreen || !heldBack
                        draft.isError = true
                        halt = interruption ?? Self.haltedByFailure
                        let reason = error is CancellationError ? "interrupted by the user" : error.localizedDescription
                        draft.lines.append("Action \(index + 1) (\(action.summary)) failed: \(reason)")
                        if index + 1 < actions.count { draft.lines.append("The \(actions.count - index - 1) action(s) after it were not executed.") }
                        break
                    }
                }
            }
            drafts.append(draft)
        }

        do {
            try await waitWhilePaused()
            if isFinished, halt == nil { return (drafts.map(\.input), true) }
            if changedScreen {
                if let note = await desktop.adoptFrontWindow() { drafts[drafts.count - 1].lines.append(note) }
                await desktop.settle()
            }
            if stopRequested { throw Stopped() }
            if needsScreenshot {
                drafts[drafts.count - 1].images.append(try await capture())
                // A skipped call must carry exactly the text above, so it gets no extra line.
                if changedScreen, drafts.last?.isError == false, let geometry {
                    let cursor = geometry.modelPoint(await desktop.pointerLocation(), in: session.coordinateSpace)
                    drafts[drafts.count - 1].lines.append("Your cursor is at (\(Int(cursor.x)), \(Int(cursor.y))).")
                }
            }
        } catch {
            carryover = drafts.map(\.input)
            throw error
        }
        return (drafts.map(\.input), false)
    }

    private func run(_ action: ComputerAction, isLast: Bool, draft: inout Draft) async throws {
        guard let geometry else { throw ActionError("No screenshot has been taken yet.") }
        let resolved = try action.resolved(in: geometry, space: session.coordinateSpace)
        let context = await desktop.context(for: resolved)
        switch SafetyPolicy.assess(resolved, context: context, mode: options.approvalMode) {
        case .allow: break
        case .refuse(let reason): throw ActionError(reason)
        case .confirm(let description):
            guard await approve(description) else {
                throw interruption == nil ? ActionError("The user declined this step (\(description)). Do not attempt it another way.") : CancellationError()
            }
            let now = await desktop.context(for: resolved)
            guard (now.bundleID, now.targetLabel, now.targetRole) == (context.bundleID, context.targetLabel, context.targetRole) else {
                throw ActionError("The screen changed while waiting for approval, so nothing was done. Look again before continuing.")
            }
        }
        set(action.watchesScreen ? .watching : .acting)
        emit(.willPerform(resolved))
        switch resolved {
        case .watch(let region, let limit):
            let changed: Bool
            do {
                changed = try await interruptible { [desktop] in try await desktop.watch(region, limit: limit) }
            } catch is CancellationError where !steering.isEmpty && !stopRequested && pauseReason == nil {
                draft.lines.append("Stopped watching, because the user sent a message.")
                return
            }
            draft.lines.append(changed ? "The screen changed." : "Nothing changed for \(Int(limit)) seconds.")
        case .screenshot:
            // The closing screenshot of the turn covers a trailing request.
            if !isLast { draft.images.append(try await capture()) }
        case .zoom(let rect):
            draft.images.append(try await desktop.zoom(rect))
            draft.lines.append("Zoomed view. Coordinates still refer to the full screenshot.")
        case .cursorPosition:
            let point = geometry.modelPoint(await desktop.pointerLocation(), in: session.coordinateSpace)
            draft.lines.append("X=\(Int(point.x)), Y=\(Int(point.y))")
        default:
            try await interruptible { [desktop] in try await desktop.perform(resolved) }
        }
    }

    private func approve(_ description: String) async -> Bool {
        set(.approval(description))
        return await withCheckedContinuation { approvalWaiter = $0 }
    }

    private func ask(_ question: String, isConfirmation: Bool) async -> String {
        if isConfirmation {
            let approved = await approve(question)
            return approved ? "The user approved this step." : interruption ?? "The user declined. Do not do this another way."
        }
        set(.question(question))
        let answer = await withCheckedContinuation { answerWaiter = $0 }
        return answer.map { "The user answered: \($0)" } ?? interruption ?? "The user did not answer."
    }

    private func set(_ phase: Phase) {
        guard self.phase != phase else { return }
        self.phase = phase
        emit(.phase(phase))
    }
}

extension ComputerAction {
    var watchesScreen: Bool { if case .watch = self { true } else { false } }

    /// Converts model coordinates to global display points.
    public func resolved(in geometry: ScreenGeometry, space: CoordinateSpace) throws -> ComputerAction {
        func map(_ point: CGPoint?) throws -> CGPoint? { try point.map { try geometry.globalPoint($0, in: space) } }
        switch self {
        case .click(let point, let button, let count, let modifiers): return .click(try map(point), button: button, count: count, modifiers: modifiers)
        case .move(let point): return .move(try geometry.globalPoint(point, in: space))
        case .drag(let path, let button, let modifiers): return .drag(try path.map { try geometry.globalPoint($0, in: space) }, button: button, modifiers: modifiers)
        case .scroll(let point, let dx, let dy, let modifiers): return .scroll(try map(point), dx: dx, dy: dy, modifiers: modifiers)
        case .zoom(let rect): return .zoom(try geometry.globalRect(rect, in: space))
        case .watch(let rect?, let limit): return .watch(try geometry.globalRect(rect, in: space), limit: limit)
        default: return self
        }
    }
}

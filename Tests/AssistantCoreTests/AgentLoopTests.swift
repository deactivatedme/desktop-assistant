import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import AssistantCore

/// Returns scripted turns. A turn of nil hangs until it is cancelled.
private final class ScriptedSession: ModelSession {
    let coordinateSpace = CoordinateSpace.pixels
    private let turns: Mutex<[Result<TurnResult, ProviderError>?]>
    private let log: Mutex<[[TurnInput]]> = Mutex([])
    let delay = Mutex(Duration.zero)
    var inputs: [[TurnInput]] { log.withLock { $0 } }

    init(_ turns: [Result<TurnResult, ProviderError>?]) { self.turns = Mutex(turns) }

    func send(_ input: [TurnInput], onEvent: @escaping @Sendable (StreamEvent) -> Void) async throws -> TurnResult {
        log.withLock { $0.append(input) }
        let next = turns.withLock { $0.isEmpty ? .success(TurnResult(text: "", toolCalls: [ToolCall(id: "end", kind: .finish(.done, message: "Done"))])) : $0.removeFirst() }
        try await Task.sleep(for: delay.withLock { $0 })
        guard let next else {
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        return try next.get()
    }

    func close() async {}
    let resets = Mutex(0)
    func reset() async { resets.withLock { $0 += 1 } }
}

private final class FakeDesktop: Desktop {
    let performed: Mutex<[ComputerAction]> = Mutex([])
    let context = Mutex(ActionContext(bundleID: "app", appName: "App"))
    let failing = Mutex<ComputerAction?>(nil)
    let slow = Mutex(false)
    var actions: [ComputerAction] { performed.withLock { $0 } }

    func capture() async throws -> Screenshot {
        Screenshot(jpeg: Data([1]), geometry: ScreenGeometry(display: CGRect(x: 0, y: 0, width: 1440, height: 900), imageSize: CGSize(width: 720, height: 450)))
    }
    func zoom(_ rect: CGRect) async throws -> Data { Data([2]) }
    func pointerLocation() async -> CGPoint { CGPoint(x: 100, y: 50) }
    func context(for action: ComputerAction) async -> ActionContext { context.withLock { $0 } }
    func perform(_ action: ComputerAction) async throws {
        if failing.withLock({ $0 == action }) { throw ActionError("no such app") }
        performed.withLock { $0.append(action) }
        if slow.withLock({ $0 }) { try await Task.sleep(for: .seconds(60)) }
    }
    func settle() async {}
    let watched: Mutex<[CGRect?]> = Mutex([])
    let screenChanges = Mutex(true)
    let targetMoved = Mutex(false)
    func watch(_ region: CGRect?, limit: Double) async throws -> Bool {
        watched.withLock { $0.append(region) }
        if slow.withLock({ $0 }) { try await Task.sleep(for: .seconds(60)) }
        return screenChanges.withLock { $0 }
    }
    func hasChanged(near point: CGPoint) async -> Bool { targetMoved.withLock { $0 } }
    let sketches: Mutex<[[Drawing]]> = Mutex([])
    func draw(_ drawings: [Drawing], clearFirst: Bool) async { sketches.withLock { $0.append(drawings) } }
    func adoptFrontWindow() async -> String? { nil }
}

@MainActor
private final class Harness {
    let session: ScriptedSession
    let desktop = FakeDesktop()
    private(set) var loop: AgentLoop!
    var outcomes: [AgentLoop.Outcome] = []
    var notices: [String] = []
    var answers: [String] = []

    init(_ turns: [Result<TurnResult, ProviderError>?], options: AgentLoop.Options = .init()) {
        session = ScriptedSession(turns)
        loop = AgentLoop(session: session, desktop: desktop, options: options) { [unowned self] event in
            switch event {
            case .ended(let outcome): outcomes.append(outcome)
            case .notice(let text): notices.append(text)
            case .answer(let text): answers.append(text)
            default: break
            }
        }
    }

    func start(_ text: String = "Go") -> Task<Void, Never> { Task { await loop.run(text) } }
    func waitFor(_ phase: AgentLoop.Phase) async -> Bool { await eventually { self.loop.phase == phase } }
}

private func turn(_ calls: [ToolCall], text: String = "") -> Result<TurnResult, ProviderError>? { .success(TurnResult(text: text, toolCalls: calls)) }
private func computer(_ actions: ComputerAction..., id: String = "c1") -> ToolCall { ToolCall(id: id, kind: .computer(actions, note: "note")) }
private func click(_ x: Double, _ y: Double) -> ComputerAction { .click(CGPoint(x: x, y: y), button: .left, count: 1, modifiers: []) }

private func toolResult(_ input: TurnInput?) -> (id: String, text: String, images: Int, isError: Bool)? {
    guard case .toolResult(let id, let text, let images, let isError)? = input else { return nil }
    return (id, text, images.count, isError)
}

private func userText(_ input: TurnInput?) -> String? {
    guard case .user(let text, _)? = input else { return nil }
    return text
}

@MainActor
struct AgentLoopTests {
    @Test func runsActionsInScreenPointsAndReturnsAScreenshot() async throws {
        let harness = Harness([turn([computer(click(10, 20), .type("hi"))])])
        await harness.loop.run("Go")
        #expect(harness.desktop.actions == [click(20, 40), .type("hi")])
        #expect(harness.outcomes == [.finished])
        let result = try #require(toolResult(harness.session.inputs[1].first))
        #expect(result == ("c1", "Your cursor is at (50, 25).", 1, false))
    }

    @Test func outOfBoundsAndFailedActionsHaltTheTurn() async throws {
        let harness = Harness([turn([computer(click(9999, 1), .type("no"), id: "a"), computer(.type("no"), id: "b")])])
        await harness.loop.run("Go")
        #expect(harness.desktop.actions.isEmpty)
        let results = harness.session.inputs[1].map(toolResult)
        #expect(results.allSatisfy { $0?.isError == true })
        #expect(results[1]?.text == AgentLoop.haltedByFailure && results[1]?.images == 1)
    }

    @Test func stopIsImmediateWhileThinkingAndActing() async {
        let thinking = Harness([nil])
        var task = thinking.start()
        #expect(await eventually { thinking.session.inputs.count == 1 })
        thinking.loop.stop()
        await task.value
        #expect(thinking.outcomes == [.stopped] && !thinking.loop.isRunning)

        let acting = Harness([turn([computer(click(1, 1), click(2, 2))])])
        acting.desktop.slow.withLock { $0 = true }
        task = acting.start()
        #expect(await eventually { acting.desktop.actions.count == 1 })
        acting.loop.stop()
        await task.value
        #expect(acting.outcomes == [.stopped] && acting.desktop.actions == [click(2, 2)])

        // The abandoned tool call is answered before the next instruction, or providers would reject it.
        acting.desktop.slow.withLock { $0 = false }
        await acting.loop.run("Something else")
        let next = acting.session.inputs[1]
        #expect(toolResult(next.first)?.id == "c1" && userText(next.last) == "Something else")
        #expect(acting.outcomes.last == .finished)
    }

    @Test func aMessageInterruptsNothingAndArrivesWithTheResults() async throws {
        let harness = Harness([turn([computer(click(1, 1), click(2, 2))])])
        harness.session.delay.withLock { $0 = .milliseconds(80) }
        let task = harness.start("Play a game")
        #expect(await eventually { harness.session.inputs.count == 1 })
        harness.loop.steer("Then review it")
        await task.value
        #expect(harness.desktop.actions == [click(2, 2), click(4, 4)])
        let next = harness.session.inputs[1]
        #expect(toolResult(next[0])?.isError == false && userText(next[1])?.hasPrefix("Then review it") == true)
        // With two things asked for, finishing is checked against both once.
        let review = try #require(toolResult(harness.session.inputs[2].first))
        #expect(review.text.contains("- Play a game") && review.text.contains("- Then review it") && review.images == 1)
        #expect(harness.session.inputs.count == 3 && harness.outcomes == [.finished])
    }

    @Test func aMessageWakesItFromWatching() async {
        let harness = Harness([turn([computer(.watch(nil, limit: 120))])])
        harness.desktop.slow.withLock { $0 = true }
        let task = harness.start()
        #expect(await harness.waitFor(.watching))
        harness.desktop.slow.withLock { $0 = false }
        harness.loop.steer("Actually, resign")
        await task.value
        let next = harness.session.inputs[1]
        #expect(toolResult(next[0])?.isError == false && userText(next[1])?.hasPrefix("Actually, resign") == true)
    }

    @Test func wordsAloneDoNotEndTheTask() async {
        let harness = Harness([turn([], text: "I will start now."), turn([computer(click(1, 1))])])
        await harness.loop.run("Go")
        #expect(userText(harness.session.inputs[1].first)?.contains("Only finish ends the task") == true)
        #expect(harness.desktop.actions.count == 1 && harness.outcomes == [.finished])
        #expect(harness.answers == ["I will start now.", "Done"])

        // A model that never calls finish still ends eventually.
        let chatty = Harness(Array(repeating: turn([], text: "Hello"), count: 9))
        await chatty.loop.run("Hi")
        #expect(chatty.session.inputs.count == 4 && chatty.outcomes == [.finished])
    }

    @Test func givingUpIsQuestionedOnce() async {
        let blocked = ToolCall(id: "b", kind: .finish(.blocked, message: "No luck"))
        let harness = Harness([turn([computer(click(1, 1))]), turn([blocked]), turn([blocked])])
        await harness.loop.run("Go")
        #expect(toolResult(harness.session.inputs[2].first)?.text.contains("different approach") == true)
        #expect(harness.answers == ["No luck"] && harness.outcomes == [.finished])
        // Declining from the outset is respected.
        let refusal = Harness([turn([blocked])])
        await refusal.loop.run("Go")
        #expect(refusal.session.inputs.count == 1)
    }

    @Test func longTasksAreCondensedAndCarryOn() async throws {
        var metrics = TurnMetrics()
        metrics.inputTokens = 200_000
        let heavy = TurnResult(text: "", toolCalls: [computer(click(1, 1))], metrics: metrics)
        let harness = Harness([.success(heavy), turn([], text: "Two games won; next: start game three.")])
        await harness.loop.run("Win five games")
        #expect(harness.session.resets.withLock { $0 } == 1)
        #expect(userText(harness.session.inputs[1].last)?.contains("handover note") == true)
        let fresh = try #require(userText(harness.session.inputs[2].first))
        #expect(harness.session.inputs[2].count == 1 && fresh.contains("1. Win five games") && fresh.contains("start game three"))
        #expect(harness.outcomes == [.finished])
    }

    @Test func aRejectedConversationIsReplacedInsteadOfEndingTheTask() async throws {
        let rejected = ProviderError(code: "invalid_request_error", message: "bad history", status: 400)
        let harness = Harness([turn([computer(click(1, 1))]), .failure(rejected)])
        await harness.loop.run("Go on")
        #expect(harness.session.resets.withLock { $0 } == 1 && harness.outcomes == [.finished])
        #expect(userText(harness.session.inputs[2].first)?.contains("1. Go on") == true)
        // The same error on the very first request is a real problem, so it is reported.
        let hopeless = Harness([.failure(rejected)])
        await hopeless.loop.run("Go")
        #expect(hopeless.outcomes == [.failed(rejected)])
    }

    @Test func pauseHoldsUntilResumed() async {
        let harness = Harness([turn([computer(click(1, 1), click(2, 2))])])
        harness.desktop.slow.withLock { $0 = true }
        let task = harness.start()
        #expect(await eventually { harness.desktop.actions.count == 1 })
        harness.desktop.slow.withLock { $0 = false }
        harness.loop.pause("You took over")
        #expect(await harness.waitFor(.paused("You took over")))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(harness.session.inputs.count == 1 && harness.desktop.actions.count == 1)
        harness.loop.resume()
        await task.value
        #expect(harness.desktop.actions.count == 1 && harness.outcomes == [.finished])
        #expect(toolResult(harness.session.inputs[1].first)?.text.contains("interrupted by the user") == true)
    }

    @Test func aGentlePauseKeepsTheRequestAndThenActs() async {
        let harness = Harness([turn([computer(click(1, 1))])])
        harness.session.delay.withLock { $0 = .milliseconds(120) }
        let task = harness.start()
        #expect(await eventually { harness.session.inputs.count == 1 })
        harness.loop.pause("Waiting for you", gently: true)
        #expect(harness.loop.phase == .thinking)
        #expect(await harness.waitFor(.paused("Waiting for you")))
        #expect(harness.desktop.actions.isEmpty)
        harness.loop.resume()
        await task.value
        #expect(harness.desktop.actions.count == 1 && harness.session.inputs.count == 2)
    }

    @Test func watchingReportsWhatHappened() async {
        for changes in [true, false] {
            let harness = Harness([turn([computer(.watch(CGRect(x: 10, y: 10, width: 20, height: 20), limit: 30))])])
            harness.desktop.screenChanges.withLock { $0 = changes }
            await harness.loop.run("Tell me when it moves")
            #expect(harness.desktop.watched.withLock { $0 } == [CGRect(x: 20, y: 20, width: 40, height: 40)])
            let result = toolResult(harness.session.inputs[1].first)
            #expect(result?.text == (changes ? "The screen changed." : "Nothing changed for 30 seconds.") && result?.images == 1)
        }
    }

    @Test func watchingCanBeStoppedAtOnce() async {
        let harness = Harness([turn([computer(.watch(nil, limit: 120))])])
        harness.desktop.slow.withLock { $0 = true }
        let task = harness.start()
        #expect(await harness.waitFor(.watching))
        harness.loop.stop()
        await task.value
        #expect(harness.outcomes == [.stopped])
    }

    @Test func aClickOnAMovedTargetIsHeldBackOnlyOnce() async {
        let harness = Harness([turn([computer(click(1, 1))]), turn([computer(click(1, 1), id: "c2")])])
        harness.desktop.targetMoved.withLock { $0 = true }
        await harness.loop.run("Go")
        #expect(toolResult(harness.session.inputs[1].first)?.isError == true && toolResult(harness.session.inputs[1].first)?.images == 1)
        #expect(harness.desktop.actions == [click(2, 2)] && harness.outcomes == [.finished])
    }

    @Test func pauseWhileThinkingRestartsWithAFreshScreen() async {
        let harness = Harness([nil])
        let task = harness.start()
        #expect(await eventually { harness.session.inputs.count == 1 })
        harness.loop.pause("You took over")
        #expect(await harness.waitFor(.paused("You took over")))
        harness.loop.resume()
        await task.value
        #expect(userText(harness.session.inputs[1].first)?.contains("used the computer myself") == true)
    }

    @Test func riskyStepNeedsApproval() async throws {
        for approve in [true, false] {
            let harness = Harness([turn([computer(click(1, 1))])])
            harness.desktop.context.withLock { $0.targetLabel = "Send"; $0.targetRole = "AXButton" }
            let task = harness.start()
            #expect(await harness.waitFor(.approval("Click “Send” in App")))
            #expect(harness.desktop.actions.isEmpty)
            harness.loop.respond(approved: approve)
            await task.value
            #expect(harness.desktop.actions.count == (approve ? 1 : 0))
            #expect(toolResult(harness.session.inputs[1].first)?.isError == !approve)
        }
    }

    @Test func approvalIsVoidIfTheScreenChanged() async {
        let harness = Harness([turn([computer(click(1, 1))])])
        harness.desktop.context.withLock { $0.targetLabel = "Send"; $0.targetRole = "AXButton" }
        let task = harness.start()
        #expect(await harness.waitFor(.approval("Click “Send” in App")))
        harness.desktop.context.withLock { $0.targetLabel = "Delete" }
        harness.loop.respond(approved: true)
        await task.value
        #expect(harness.desktop.actions.isEmpty)
    }

    @Test func stopWhileWaitingForApprovalNeverActs() async {
        let harness = Harness([turn([computer(click(1, 1))])])
        harness.desktop.context.withLock { $0.targetLabel = "Delete"; $0.targetRole = "AXButton" }
        let task = harness.start()
        #expect(await harness.waitFor(.approval("Click “Delete” in App")))
        harness.loop.stop()
        await task.value
        #expect(harness.desktop.actions.isEmpty && harness.outcomes == [.stopped])
    }

    @Test func questionsAreAnsweredByTheNextMessage() async {
        let harness = Harness([turn([ToolCall(id: "q", kind: .askUser(question: "Which Alex?", isConfirmation: false))])])
        let task = harness.start()
        #expect(await harness.waitFor(.question("Which Alex?")))
        harness.loop.steer("Alex Kim")
        await task.value
        #expect(toolResult(harness.session.inputs[1].first)?.text == "The user answered: Alex Kim")
    }

    @Test func retriesTransientErrorsWithoutRepeatingInput() async {
        let harness = Harness([.failure(ProviderError(message: "Busy.", status: 503, retryable: true))])
        await harness.loop.run("Go")
        #expect(harness.session.inputs.map(\.count) == [1, 0])
        #expect(harness.outcomes == [.finished] && harness.notices.count == 1)
    }

    @Test func reportsPermanentErrors() async {
        let error = ProviderError(code: "x", message: "No access", status: 403)
        let harness = Harness([.failure(error)])
        await harness.loop.run("Go")
        #expect(harness.outcomes == [.failed(error)])
    }

    @Test func stopsAtTheStepLimit() async {
        let harness = Harness(Array(repeating: turn([computer(click(1, 1))]), count: 9), options: .init(maxSteps: 3))
        await harness.loop.run("Go")
        #expect(harness.session.inputs.count == 3)
        guard case .failed(let error)? = harness.outcomes.last else { return #expect(Bool(false)) }
        #expect(error.code == "step_limit")
    }

    @Test func aFinalDrawingEndsTheTurnAndIsReportedNextTime() async {
        let circle = Drawing(.ellipse(CGRect(x: 10, y: 10, width: 20, height: 20)))
        let harness = Harness([turn([ToolCall(id: "d", kind: .draw(Sketch(drawings: [circle], finalMessage: "There.")))])])
        await harness.loop.run("Where is it?")
        #expect(harness.session.inputs.count == 1 && harness.outcomes == [.finished] && harness.answers == ["There."])
        #expect(harness.desktop.sketches.withLock { $0 } == [[Drawing(.ellipse(CGRect(x: 20, y: 20, width: 40, height: 40)))]])
        await harness.loop.run("Thanks")
        #expect(toolResult(harness.session.inputs[1].first)?.id == "d" && userText(harness.session.inputs[1].last) == "Thanks")
    }

    @Test func anUnfinishedDrawingReturnsAScreenshotToCheck() async {
        let harness = Harness([turn([ToolCall(id: "d", kind: .draw(Sketch(drawings: [Drawing(.text("Hi", .zero))])))])])
        await harness.loop.run("Label it")
        #expect(toolResult(harness.session.inputs[1].first)?.images == 1)
    }

    @Test func zoomReturnsOnlyTheZoomedImage() async {
        let harness = Harness([turn([computer(.zoom(CGRect(x: 0, y: 0, width: 100, height: 100)))])])
        await harness.loop.run("Go")
        #expect(toolResult(harness.session.inputs[1].first)?.images == 1)
        #expect(harness.desktop.actions.isEmpty)
    }
}

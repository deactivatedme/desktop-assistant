import Foundation

/// The app, window and tab being worked in. These are identities, never titles: pages rename themselves all the time.
public struct Workplace: Sendable, Hashable {
    public var app: Int32
    public var window: UInt
    /// Zero when the window has no recognizable tabs.
    public var tab: UInt

    public init(app: Int32, window: UInt, tab: UInt = 0) {
        self.app = app
        self.window = window
        self.tab = tab
    }

    /// Tab bars can disappear, for example in full screen. Only two known, different tabs count as a switch.
    func isSamePlace(as other: Workplace) -> Bool {
        app == other.app && window == other.window && (tab == other.tab || tab == 0 || other.tab == 0)
    }
}

/// Decides when the assistant should wait for the person at the computer, and when it may carry on.
///
/// Pointer movement never makes it wait. A click or keystroke makes it wait briefly. Leaving for another app or tab
/// makes it wait until they come back, or until they have been inactive for a few seconds.
public struct AttentionTracker: Sendable {
    public enum Decision: Sendable, Equatable {
        case none, wait, resume
        /// The user has gone quiet somewhere else: go back to this place and carry on.
        case takeBack(Workplace)
    }

    public private(set) var isWaiting = false
    public private(set) var home: Workplace?
    /// Seconds of inactivity elsewhere before work resumes. Nil waits until the user comes back.
    public var takeBackAfter: TimeInterval?
    private var lastInput = Date.distantPast
    private var lastAction = Date.distantPast

    static let quietTime: TimeInterval = 0.8
    /// Apps and pages opened by an action can still be coming forward for a while after it.
    static let actionSettling: TimeInterval = 3

    public init(takeBackAfter: TimeInterval? = nil) { self.takeBackAfter = takeBackAfter }

    /// Moving or scrolling. It only shows that someone who already has the Mac is still using it.
    public mutating func userMoved(at now: Date) {
        if isWaiting { lastInput = now }
    }

    public mutating func userInput(at now: Date) -> Decision {
        lastInput = now
        guard !isWaiting else { return .none }
        isWaiting = true
        return .wait
    }

    /// Called a few times a second while a task runs.
    public mutating func sample(_ place: Workplace, isActing: Bool, at now: Date) -> Decision {
        if isActing { lastAction = now }
        if isWaiting {
            guard let home else { return .none }
            let quiet = now.timeIntervalSince(lastInput)
            if place.isSamePlace(as: home) {
                guard quiet >= Self.quietTime else { return .none }
                isWaiting = false
                return .resume
            }
            guard let takeBackAfter, quiet >= takeBackAfter else { return .none }
            isWaiting = false
            // Going back takes a moment, during which the other app is still in front.
            lastAction = now
            return .takeBack(home)
        }
        // Windows and tabs also open by themselves, so without input only a different app means the user left.
        if let home, place.app != home.app, now.timeIntervalSince(lastAction) > Self.actionSettling {
            isWaiting = true
            lastInput = now
            return .wait
        }
        home = place
        return .none
    }

    /// The user pressed Continue or gave a new instruction, so wherever they are now is where work goes on.
    public mutating func acceptCurrentPlace(at now: Date) {
        isWaiting = false
        home = nil
        lastAction = now
    }
}

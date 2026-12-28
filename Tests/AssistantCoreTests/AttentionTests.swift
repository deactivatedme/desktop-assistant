import Foundation
import Testing
@testable import AssistantCore

struct AttentionTests {
    private let page = Workplace(app: 1, window: 10, tab: 100), otherTab = Workplace(app: 1, window: 10, tab: 101), otherApp = Workplace(app: 2, window: 20)
    private let start = Date(timeIntervalSince1970: 1000)

    private func working() -> AttentionTracker {
        var tracker = AttentionTracker()
        #expect(tracker.sample(page, isActing: true, at: start) == .none)
        #expect(tracker.sample(page, isActing: false, at: start + 5) == .none)
        return tracker
    }

    @Test func aClickInTheSamePlaceOnlyWaitsBriefly() {
        var tracker = working()
        #expect(tracker.userInput(at: start + 6) == .wait)
        #expect(tracker.sample(page, isActing: false, at: start + 6.5) == .none)
        #expect(tracker.userInput(at: start + 7) == .none)
        #expect(tracker.sample(page, isActing: false, at: start + 7.5) == .none)
        #expect(tracker.sample(page, isActing: false, at: start + 8.3) == .resume)
        #expect(!tracker.isWaiting)
    }

    @Test func switchingTabsWaitsUntilTheUserComesBack() {
        var tracker = working()
        #expect(tracker.userInput(at: start + 6) == .wait)
        for second in 7..<60 { #expect(tracker.sample(otherTab, isActing: false, at: start + Double(second)) == .none) }
        _ = tracker.userInput(at: start + 60)
        #expect(tracker.sample(page, isActing: false, at: start + 60.5) == .none)
        #expect(tracker.sample(page, isActing: false, at: start + 61.5) == .resume)
    }

    @Test func switchingAppsWithoutAnyVisibleInputAlsoWaits() {
        var tracker = working()
        #expect(tracker.sample(otherApp, isActing: false, at: start + 6) == .wait)
        #expect(tracker.sample(page, isActing: false, at: start + 8) == .resume)
    }

    @Test func theAssistantsOwnSwitchesAndNewTabsDoNotWait() {
        var tracker = working()
        #expect(tracker.sample(otherApp, isActing: true, at: start + 6) == .none)
        #expect(tracker.sample(page, isActing: false, at: start + 7) == .none)
        #expect(tracker.sample(otherTab, isActing: false, at: start + 20) == .none)
        #expect(!tracker.isWaiting)
    }

    @Test func continuingAdoptsTheNewPlace() {
        var tracker = working()
        _ = tracker.userInput(at: start + 6)
        tracker.acceptCurrentPlace(at: start + 10)
        #expect(tracker.sample(otherApp, isActing: false, at: start + 11) == .none)
        #expect(tracker.sample(otherApp, isActing: false, at: start + 30) == .none)
    }

    /// Regression: places used to be compared by window title, so a page that renamed itself after a click (chess
    /// sites do this every turn) left the assistant waiting for good.
    @Test func losingSightOfTheTabBarDoesNotStrandTheTask() {
        var tracker = working()
        _ = tracker.userInput(at: start + 6)
        #expect(tracker.sample(Workplace(app: 1, window: 10, tab: 0), isActing: false, at: start + 7) == .resume)
    }

    @Test func takesBackOnceTheUserGoesQuietElsewhere() {
        var tracker = AttentionTracker(takeBackAfter: 5)
        _ = tracker.sample(page, isActing: false, at: start)
        _ = tracker.userInput(at: start + 1)
        #expect(tracker.sample(otherTab, isActing: false, at: start + 5) == .none)
        tracker.userMoved(at: start + 5.5)
        #expect(tracker.sample(otherTab, isActing: false, at: start + 9) == .none)
        #expect(tracker.sample(otherTab, isActing: false, at: start + 10.6) == .takeBack(page))
        #expect(!tracker.isWaiting)
        #expect(tracker.sample(otherApp, isActing: false, at: start + 11) == .none)
    }
}

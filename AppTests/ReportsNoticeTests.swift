import Foundation
import Testing
@testable import Trackex

/// The one notice about crash reports and usage counts (#9): shown once to a phone that updates, never to a new one.
@Suite @MainActor struct ReportsNoticeTests {
    private func router(_ defaults: UserDefaults) -> ShellRouter {
        ShellRouter(hub: ScriptedHub(state: .unpaired), defaults: defaults)
    }

    @Test func aPhoneThatUpdatesIsToldUntilItAnswersAndThenNeverAgain() {
        let defaults = freshDefaults()
        defaults.set(true, forKey: ShellRouter.finishedKey)
        #expect(router(defaults).reportsNoticeDue)
        let unanswered = router(defaults)
        #expect(unanswered.reportsNoticeDue, "closing the app does not count as an answer")
        unanswered.settleReportsNotice()
        #expect(!unanswered.reportsNoticeDue)
        #expect(!router(defaults).reportsNoticeDue)
    }

    @Test func aNewPhoneIsToldByFirstRunOnly() {
        let defaults = freshDefaults()
        let fresh = router(defaults)
        #expect(!fresh.reportsNoticeDue)
        fresh.finishOnboarding()
        #expect(!fresh.reportsNoticeDue)
        #expect(!router(defaults).reportsNoticeDue)
    }

    @Test func sampleDataHoldsTheNoticeBack() {
        #expect(ReportsNotice.isShown(due: true, sampleData: false))
        #expect(!ReportsNotice.isShown(due: true, sampleData: true))
        #expect(!ReportsNotice.isShown(due: false, sampleData: false))
    }

    @Test func theNoticeSaysWhatIsSentAndWhatIsNot() {
        #expect(ReportsNotice.message.contains("crash reports and daily usage counts"))
        #expect(ReportsNotice.message.contains("never include your location, routes or zones"))
        #expect(ReportsNotice.message.contains("there is no setting for them"))
        #expect(!ReportsNotice.message.contains("\u{2014}") && !ReportsNotice.message.contains("\u{2013}"))
    }
}

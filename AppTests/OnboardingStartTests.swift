import CoreLocation
import Testing
@testable import Trackex

/// How often the Tracking page asks the app to start tracking. The app's own gates (a reset hold, unsettled zones)
/// sit behind that one call.
@Suite @MainActor struct OnboardingStartTests {
    @MainActor private final class Spy {
        var calls: [String] = []
        var setting = LocationSetting(authorisation: .notDetermined, accuracy: .fullAccuracy)

        func step(answer: LocationSetting? = nil) -> TrackingLocationStep {
            TrackingLocationStep(
                request: {
                    self.calls.append("request")
                    if let answer { self.setting = answer }
                },
                setting: { self.setting },
                start: { self.calls.append("start") })
        }
    }

    private let always = LocationSetting(authorisation: .authorizedAlways, accuracy: .fullAccuracy)
    private let denied = LocationSetting(authorisation: .denied, accuracy: .fullAccuracy)

    @Test func aSuccessfulPromptStartsOnce() async {
        let spy = Spy()
        let outcome = await spy.step(answer: always).afterPrompt()
        #expect(outcome == .proceed)
        #expect(spy.calls == ["request", "start"])
    }

    @Test func aRefusedOrPartialPromptAsksForOneStart() async {
        for authorisation in [CLAuthorizationStatus.denied, .authorizedWhenInUse] {
            let spy = Spy()
            let answer = LocationSetting(authorisation: authorisation, accuracy: .fullAccuracy)
            let outcome = await spy.step(answer: answer).afterPrompt()
            #expect(outcome == LocationRecheck.outcome(for: answer))
            #expect(spy.calls == ["request", "start"])
        }
    }

    @Test func aReturnFromSettingsStartsOnceOnlyWhenItGoesOn() {
        let spy = Spy()
        spy.setting = denied
        #expect(spy.step().afterSettings() != .proceed)
        #expect(spy.calls.isEmpty)
        spy.setting = always
        #expect(spy.step().afterSettings() == .proceed)
        #expect(spy.calls == ["start"])
    }
}

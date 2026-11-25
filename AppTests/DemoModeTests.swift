import Foundation
import Testing
import TrackexHistory
@testable import Trackex

/// Sample data's flag (item 12G): persisted, mirrored to the seams' switch, tracking stopped on entry and
/// resumed on leaving, and the hand-over to onboarding's hub setup.
@MainActor @Suite struct DemoModeTests {
    private final class Calls {
        var stops = 0, resumes = 0, changes = 0, handOvers = 0
    }

    private func make(_ defaults: UserDefaults, _ calls: Calls, sampleData: SampleDataSwitch = SampleDataSwitch(),
                      arguments: [String] = []) -> DemoMode {
        DemoMode(
            defaults: defaults, sampleData: sampleData, stopTracking: { calls.stops += 1 },
            resumeTracking: { calls.resumes += 1 }, changed: { calls.changes += 1 }, arguments: arguments)
    }

    private func freshDefaults() -> UserDefaults {
        let name = "trackex.demo-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func enteringPersistsStopsTrackingAndSwitchesTheSeams() {
        let defaults = freshDefaults(), calls = Calls(), sampleData = SampleDataSwitch()
        let demo = make(defaults, calls, sampleData: sampleData)
        #expect(!demo.isOn && !sampleData.isOn)
        demo.enter()
        demo.enter()
        #expect(demo.isOn && sampleData.isOn)
        #expect(calls.stops == 1 && calls.changes == 1)
        // A relaunch starts in sample data.
        let relaunched = SampleDataSwitch()
        #expect(make(defaults, Calls(), sampleData: relaunched).isOn && relaunched.isOn)
    }

    @Test func leavingClearsEverythingAndHandsOverToHubSetup() {
        let defaults = freshDefaults(), calls = Calls(), sampleData = SampleDataSwitch()
        let demo = make(defaults, calls, sampleData: sampleData)
        demo.enter()
        // Without the shell's hand-over the caller opens Hub itself.
        #expect(demo.leave() == false)
        #expect(!demo.isOn && !sampleData.isOn && defaults.object(forKey: DemoMode.key) == nil)
        #expect(calls.resumes == 1 && calls.changes == 2)
        #expect(!make(defaults, Calls()).isOn)

        demo.enter()
        demo.returnToHubSetup = { calls.handOvers += 1 }
        #expect(demo.leave() == true)
        #expect(calls.handOvers == 1 && !demo.isOn)
    }

    @Test func theUITestArgumentLastsOneLaunchOnly() {
        let defaults = freshDefaults()
        #expect(make(defaults, Calls(), arguments: ["app", DemoMode.uiTestArgument, "on"]).isOn)
        #expect(defaults.object(forKey: DemoMode.key) == nil)
        #expect(!make(defaults, Calls()).isOn)
    }
}

import Foundation
import Testing
import TrackexHistory
@testable import Trackex

/// Sample data's flag (item 12G): entered only on a fresh phone, persisted and mirrored to the seams' switch,
/// the engine's gate shut while it is on, and leaving clears it and hands over to onboarding's hub setup.
@MainActor @Suite struct DemoModeTests {
    private final class Calls {
        var freshChecks = 0, changes = 0, handOvers = 0
        var fresh = true, armed = false
    }

    private func make(_ defaults: UserDefaults, _ calls: Calls, sampleData: SampleDataSwitch = SampleDataSwitch(),
                      arguments: [String] = []) -> DemoMode {
        DemoMode(
            defaults: defaults, sampleData: sampleData,
            isFresh: {
                calls.freshChecks += 1
                return calls.fresh
            },
            changed: { calls.changes += 1 }, arguments: arguments)
    }

    private func freshDefaults() -> UserDefaults {
        let name = "trackex.demo-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// #159: an armed watch (by its last context) keeps sample data off, with its own reason, until it stops.
    @Test func entryIsRefusedWhileTheWatchIsArmed() async {
        let defaults = freshDefaults(), calls = Calls(), sampleData = SampleDataSwitch()
        calls.armed = true
        let demo = DemoMode(defaults: defaults, sampleData: sampleData, isFresh: { true },
                            watchMayRecord: { calls.armed }, changed: { calls.changes += 1 }, arguments: [])
        #expect(await demo.enter() == false)
        #expect(demo.refusal == .watchArmed && !demo.isOn && !sampleData.isOn)
        #expect(defaults.object(forKey: DemoMode.key) == nil && calls.changes == 0)
        calls.armed = false
        #expect(await demo.enter())
        #expect(demo.refusal == nil && demo.isOn)
    }

    @Test func entryIsRefusedOnAPhoneThatIsPairedRecordingOrHoldsData() async {
        let defaults = freshDefaults(), calls = Calls(), sampleData = SampleDataSwitch()
        calls.fresh = false
        let demo = make(defaults, calls, sampleData: sampleData)
        #expect(await demo.enter() == false)
        #expect(!demo.isOn && !sampleData.isOn && defaults.object(forKey: DemoMode.key) == nil)
        #expect(calls.freshChecks == 1 && calls.changes == 0)
    }

    @Test func enteringOnAFreshPhonePersistsAndSwitchesTheSeams() async {
        let defaults = freshDefaults(), calls = Calls(), sampleData = SampleDataSwitch()
        let demo = make(defaults, calls, sampleData: sampleData)
        #expect(!demo.isOn && !sampleData.isOn)
        #expect(await demo.enter())
        #expect(await demo.enter())
        #expect(demo.isOn && sampleData.isOn)
        #expect(calls.freshChecks == 1 && calls.changes == 1)
        // A relaunch starts in sample data, without asking again.
        let relaunched = SampleDataSwitch(), again = Calls()
        #expect(make(defaults, again, sampleData: relaunched).isOn && relaunched.isOn)
        #expect(again.freshChecks == 0)
    }

    @Test func leavingClearsEverythingAndHandsOverToHubSetup() async {
        let defaults = freshDefaults(), calls = Calls(), sampleData = SampleDataSwitch()
        let demo = make(defaults, calls, sampleData: sampleData)
        demo.returnToHubSetup = { calls.handOvers += 1 }
        #expect(await demo.enter())
        #expect(demo.leave())
        #expect(calls.handOvers == 1)
        #expect(!demo.isOn && !sampleData.isOn && defaults.object(forKey: DemoMode.key) == nil)
        #expect(calls.changes == 2)
        // Nothing is left for the next launch.
        #expect(!make(defaults, Calls()).isOn)
        // Without the shell's hand-over the caller opens Hub itself.
        demo.returnToHubSetup = nil
        #expect(await demo.enter())
        #expect(demo.leave() == false && !demo.isOn)
    }

    @Test func theEngineGateStaysShutWhileSampleDataIsOn() {
        let sampleData = SampleDataSwitch(isOn: true)
        let gate = AppServices.recordingGate(zonesSettled: { true }, sampleData: sampleData)
        #expect(gate() == false)
        sampleData.set(false)
        #expect(gate())
        #expect(AppServices.recordingGate(zonesSettled: { false }, sampleData: sampleData)() == false)
    }

    @Test func theUITestArgumentLastsOneLaunchOnly() {
        let defaults = freshDefaults()
        #expect(make(defaults, Calls(), arguments: ["app", DemoMode.uiTestArgument, "on"]).isOn)
        #expect(defaults.object(forKey: DemoMode.key) == nil)
        #expect(!make(defaults, Calls()).isOn)
    }
}

/// The sample's trips are routed with Apple Maps when sample data starts: on entry and at a launch with the flag
/// saved, never on a refused entry or with sample data off.
@MainActor @Suite struct DemoModeRoutingTests {
    private final class Count {
        var value = 0
    }

    @Test func routesAreResolvedOnEntryAndAtALaunchWithTheFlagOn() async {
        let name = "trackex.demo-routing.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let routing = Count()
        let fresh = Locked(false)
        let demo = DemoMode(defaults: defaults, isFresh: { fresh.value }, changed: {},
                            resolveRoutes: { routing.value += 1 }, arguments: [])
        #expect(routing.value == 0)
        #expect(await demo.enter() == false)
        #expect(routing.value == 0)
        fresh.mutate { $0 = true }
        #expect(await demo.enter())
        #expect(routing.value == 1)

        let relaunched = DemoMode(defaults: defaults, isFresh: { true }, changed: {},
                                  resolveRoutes: { routing.value += 1 }, arguments: [])
        #expect(relaunched.isOn && routing.value == 2)
    }
}

/// The shell's wiring of sample data (B6-WIRE): leaving reopens onboarding at Hub setup (page 4), or at Privacy
/// while Tracking was never passed, and a relaunch resumes there too.
@MainActor @Suite struct DemoModeShellTests {
    @Test func leavingSampleDataReopensOnboardingAtHubSetup() async {
        let defaults = freshDefaults()
        let router = ShellRouter(hub: ScriptedHub(state: .unpaired), defaults: defaults)
        await router.refresh()
        router.finishOnboarding()
        #expect(router.route == .main)
        let demo = DemoMode(defaults: defaults, isFresh: { true }, changed: {}, arguments: [])
        demo.returnToHubSetup = { router.reopenOnboarding(at: .hubSetup) }
        #expect(await demo.enter())
        #expect(demo.leave())
        #expect(!demo.isOn && router.route == .onboarding && !router.onboardingFinished)
        let fresh = OnboardingFacts(locationAnswered: false, paired: false, zonesSettled: false, healthAvailable: true)
        #expect(OnboardingFlowState(saved: router.savedOnboarding, facts: fresh).page == .privacy, "Location was never asked")
        let answered = OnboardingFacts(locationAnswered: true)
        #expect(OnboardingFlowState(saved: router.savedOnboarding, facts: answered).page == .hubSetup)
        // A relaunch before finishing resumes at Hub setup, not on the map.
        let relaunched = ShellRouter(hub: ScriptedHub(state: .unpaired), defaults: defaults)
        await relaunched.refresh()
        #expect(relaunched.route == .onboarding && relaunched.savedOnboarding?.page == .hubSetup)
    }
}

import Foundation
import Testing
@testable import Trackex

/// The saved page while first run ends, and under refreshes that change nothing.
@Suite @MainActor struct OnboardingProgressTests {
    private final class CountingDefaults: UserDefaults {
        var writes = 0

        override func set(_ value: Any?, forKey defaultName: String) {
            writes += 1
            super.set(value, forKey: defaultName)
        }

        override func set(_ value: Int, forKey defaultName: String) {
            writes += 1
            super.set(value, forKey: defaultName)
        }

        override func set(_ value: Bool, forKey defaultName: String) {
            writes += 1
            super.set(value, forKey: defaultName)
        }
    }

    /// Holds a read of the facts open until `release()`.
    @MainActor
    private final class HeldHost: OnboardingHost {
        let router: ShellRouter
        var facts = OnboardingFacts(locationAnswered: true, paired: true, zonesSettled: true, healthAvailable: true)
        var holds = false
        private var held: CheckedContinuation<Void, Never>?
        var isHolding: Bool { held != nil }

        init(defaults: UserDefaults) {
            router = ShellRouter(hub: ScriptedHub(state: .unpaired), defaults: defaults)
        }

        func onboardingFacts() async -> OnboardingFacts {
            if holds { await withCheckedContinuation { held = $0 } }
            return facts
        }

        func release() {
            holds = false
            held?.resume()
            held = nil
        }

        func finishOnboarding() { router.finishOnboarding() }
    }

    private func countingDefaults() -> CountingDefaults {
        let name = "trackex-apptests-\(UUID().uuidString)"
        let defaults = CountingDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private struct HeldRefresh {
        let coordinator: OnboardingCoordinator
        let host: HeldHost
        let refresh: Task<Void, Never>
    }

    /// The coordinator on page 8, with a foreground refresh suspended in its read of the facts.
    private func heldOnLoading(_ defaults: UserDefaults) async -> HeldRefresh {
        let host = HeldHost(defaults: defaults)
        host.router.saveOnboarding(OnboardingFlowState.Saved(page: .loading, hubDeferred: false, trackingPassed: true))
        let coordinator = OnboardingCoordinator(host: host)
        await coordinator.start()
        #expect(coordinator.flow?.page == .loading)
        host.holds = true
        let refresh = Task { await coordinator.refreshFacts() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !host.isHolding, ContinuousClock.now < deadline { await Task.yield() }
        #expect(host.isHolding, "The refresh did not start reading the onboarding facts.")
        return HeldRefresh(coordinator: coordinator, host: host, refresh: refresh)
    }

    private func expectFinished(_ host: HeldHost, _ defaults: UserDefaults) {
        #expect(host.router.savedOnboarding == nil && host.router.onboardingFinished)
        #expect(defaults.bool(forKey: ShellRouter.onboardingTrackingPassedKey))
        #expect(defaults.string(forKey: AppTab.storageKey) == AppTab.map.rawValue)
    }

    @Test func aRefreshReleasedAfterFinishLeavesTheProgressCleared() async {
        let defaults = countingDefaults()
        let held = await heldOnLoading(defaults)
        held.coordinator.finish()
        // A lost pairing makes the late page differ from the one saved before.
        held.host.facts.paired = false
        held.host.release()
        await held.refresh.value
        expectFinished(held.host, defaults)
    }

    /// Sample data ends first run through the app, not through the coordinator.
    @Test func aRefreshReleasedAfterTheAppFinishedLeavesTheProgressCleared() async {
        let defaults = countingDefaults()
        let held = await heldOnLoading(defaults)
        held.host.finishOnboarding()
        held.host.release()
        await held.refresh.value
        expectFinished(held.host, defaults)
    }

    /// The old flow stays silent even once onboarding is reopened (leaving sample data).
    @Test func aRefreshReleasedAfterReopeningKeepsTheReopenedPage() async {
        let defaults = countingDefaults()
        let held = await heldOnLoading(defaults)
        held.coordinator.finish()
        held.host.router.reopenOnboarding(at: .hubSetup)
        held.host.release()
        await held.refresh.value
        #expect(held.host.router.savedOnboarding?.page == .hubSetup)
    }

    @Test func onlyAChangedPageIsWritten() async {
        let defaults = countingDefaults()
        let host = HeldHost(defaults: defaults)
        let coordinator = OnboardingCoordinator(host: host)
        await coordinator.start()
        #expect(host.router.savedOnboarding?.page == .connectionTest)
        let written = defaults.writes
        #expect(written > 0)
        await coordinator.refreshFacts()
        #expect(defaults.writes == written)
        host.facts.paired = false
        await coordinator.refreshFacts()
        #expect(defaults.writes > written)
        #expect(host.router.savedOnboarding?.page == .connect)
    }
}

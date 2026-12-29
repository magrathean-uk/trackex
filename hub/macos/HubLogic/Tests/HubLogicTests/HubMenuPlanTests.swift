import Foundation
import Testing
@testable import HubLogic

/// One state the menu is checked against: what it reads as, what it says and whether Pair is offered.
private struct MenuCase {
    let state: HubSnapshot
    let readiness: HubSnapshot.Readiness
    let headline: String
    let pairs: Bool

    init(_ state: HubSnapshot, _ readiness: HubSnapshot.Readiness, _ headline: String, _ pairs: Bool) {
        self.state = state
        self.readiness = readiness
        self.headline = headline
        self.pairs = pairs
    }
}

/// One state and the note Quit is checked to show for it.
private struct QuitCase {
    let state: HubSnapshot
    let readiness: HubSnapshot.Readiness
    let note: String

    init(_ state: HubSnapshot, _ readiness: HubSnapshot.Readiness, _ note: String) {
        self.state = state
        self.readiness = readiness
        self.note = note
    }
}

/// #313: the menu says what is known about the hub and no more. Synthetic snapshots only.
@Suite struct HubMenuPlanTests {
    private let now = Date(timeIntervalSince1970: 1_781_604_000)

    private func status(running: Bool = true, state: String? = nil, devices: Int? = 2) -> HubStatus {
        HubStatus(version: "1.0.0", hubUrl: "https://hub.example.test:8443", lan: true, running: running, state: state,
                  devicesActive: devices, tlsPin: nil)
    }

    private func snapshot(
        loaded: Bool = true, config: Bool = true, installed: Bool = true, read: HubStatusRead, owner: String? = nil
    ) -> HubSnapshot {
        HubSnapshot(read: true, configExists: config, installed: installed, loaded: loaded, foreignOwner: owner,
                    statusRead: read, checkedAt: now)
    }

    private func titles(_ plan: HubMenuPlan) -> [String] { plan.entries.filter { !$0.isSeparator }.map(\.title) }
    private func entry(_ plan: HubMenuPlan, _ id: HubMenuPlan.EntryID) -> HubMenuPlan.Entry? {
        plan.entries.first { $0.id == id }
    }

    @Test func eachStateHasItsOwnHeadlineAndPairDecision() {
        let cases = [
            MenuCase(HubSnapshot(), .checking, "Checking the hub…", false),
            MenuCase(snapshot(loaded: false, config: false, installed: false, read: .notAsked), .notSetUp, "Hub not set up", false),
            MenuCase(snapshot(loaded: false, read: .notAsked), .stopped, "Hub stopped", false),
            MenuCase(snapshot(read: .checking), .checking, "Checking the hub…", false),
            MenuCase(snapshot(read: .answered(status(running: false))), .starting, "Hub starting, not answering yet", false),
            MenuCase(snapshot(read: .answered(status(running: false, state: "port_taken"))), .portTaken,
                     "Another program uses the hub's port", false),
            MenuCase(snapshot(read: .answered(status(running: false, state: "not_ready"))), .notReady,
                     "Hub answering, history not available", false),
            MenuCase(snapshot(read: .answered(status(running: false, state: "migrating"))), .migrating,
                     "Hub updating its database", false),
            MenuCase(snapshot(read: .failed), .unavailable, "Hub loaded, status not available", false),
            MenuCase(snapshot(read: .answered(status())), .answering, "Hub answering", true)
        ]
        for item in cases {
            let (state, readiness, headline, pairs) = (item.state, item.readiness, item.headline, item.pairs)
            #expect(state.readiness == readiness, "\(headline)")
            #expect(HubMenuPlan.headline(state) == headline)
            let plan = HubMenuPlan.make(state, now: now)
            #expect(entry(plan, .pair)?.enabled ?? false == pairs, "\(headline)")
            if !pairs && readiness != .notSetUp {
                #expect(entry(plan, .pairNote)?.title.isEmpty == false, "a disabled Pair says what is missing")
            }
        }
    }

    @Test func aLoadedJobIsNeverTakenAsReadyUntilTheListenerAnswers() {
        for read in [HubStatusRead.notAsked, .checking, .failed, .answered(status(running: false))] {
            let state = snapshot(read: read)
            #expect(state.readiness != .answering)
            #expect(!HubMenuPlan.pairAvailability(state).enabled)
        }
        #expect(!HubMenuPlan.headline(snapshot(read: .answered(status()))).lowercased().contains("ready"))
    }

    @Test func aHubThatKeepsEndingWithAnErrorIsNotStartingAndShowsItsLastLogLine() {
        // Another program holds the port and nothing has made a certificate yet, so the status read cannot tell.
        var state = snapshot(read: .answered(status(running: false, state: "no_answer")))
        state.failing = true
        let line = "2026-06-16T10:00:00Z trackex-hub: cannot bind 0.0.0.0:8443: Address already in use"
        state.lastLogLine = line
        #expect(state.readiness == .failing)
        let plan = HubMenuPlan.make(state, now: now)
        #expect(titles(plan).prefix(2) == ["Hub stopped with an error, trying again", "Log: \(line)"])
        #expect(entry(plan, .pair)?.enabled == false)
        // The log line stays beside the better answer, and goes once the hub answers.
        state.statusRead = .answered(status(running: false, state: "port_taken"))
        #expect(state.readiness == .portTaken && titles(HubMenuPlan.make(state, now: now)).contains("Log: \(line)"))
        state.statusRead = .answered(status())
        #expect(state.readiness == .answering)
        #expect(!titles(HubMenuPlan.make(state, now: now)).contains { $0.hasPrefix("Log:") })
        let long = HubMenuPlan.logEntry(String(repeating: "x", count: 400))
        #expect(long.title.count < 120 && long.detail?.count == 400)
    }

    @Test func aMigratingHubOffersNoServiceChangeUntilItIsDone() {
        let changes = [HubMenuPlan.EntryID.startOrStop, .keepAwake, .removeService, .deleteData]
        let migrating = snapshot(read: .answered(status(running: false, state: "migrating")))
        let during = HubMenuPlan.make(migrating, now: now)
        for id in changes {
            #expect(entry(during, id)?.enabled == false, "\(id) while migrating")
        }
        #expect(entry(during, .openLog)?.enabled == true && entry(during, .quit)?.enabled == true)
        let after = HubMenuPlan.make(snapshot(read: .answered(status())), now: now)
        for id in changes {
            #expect(entry(after, id)?.enabled == true, "\(id) after migrating")
        }
        // Ownership limits are unchanged.
        let foreign = HubMenuPlan.make(snapshot(read: .answered(status()), owner: "Another install runs it"), now: now)
        #expect(entry(foreign, .removeService)?.enabled == false && entry(foreign, .deleteData)?.enabled == false)
    }

    @Test func quitClaimsThatTheHubRunsOnlyWhenThatIsKnown() {
        let neutral = "Quit closes this menu only. It does not change the hub."
        let running = "Quit closes this menu only. The hub keeps running."
        var failed = snapshot(read: .answered(status(running: false, state: "no_answer")))
        failed.failing = true
        let cases = [
            QuitCase(failed, .failing, neutral),
            QuitCase(snapshot(read: .failed), .unavailable, neutral),
            QuitCase(snapshot(read: .answered(status(running: false))), .starting, neutral),
            QuitCase(snapshot(read: .checking), .checking, neutral),
            QuitCase(snapshot(read: .answered(status(running: false, state: "port_taken"))), .portTaken, neutral),
            QuitCase(snapshot(loaded: false, read: .notAsked), .stopped, "Quit closes this menu only. The hub is not running."),
            QuitCase(snapshot(read: .answered(status())), .answering, running),
            QuitCase(snapshot(read: .answered(status(running: false, state: "not_ready"))), .notReady, running),
            QuitCase(snapshot(read: .answered(status(running: false, state: "migrating"))), .migrating, running)
        ]
        for item in cases {
            let (state, readiness, note) = (item.state, item.readiness, item.note)
            #expect(state.readiness == readiness)
            #expect(entry(HubMenuPlan.make(state, now: now), .quitNote)?.title == note, "\(readiness)")
        }
    }

    @Test func anActionUnderWayIsNamedAndNothingElseCanBeStartedBesideIt() {
        let plan = HubMenuPlan.make(snapshot(read: .answered(status())), now: now)
        #expect(plan.whileWorking(nil) == plan)
        let working = plan.whileWorking("Restarting the hub…")
        #expect(titles(working).first == "Restarting the hub…")
        for id in [HubMenuPlan.EntryID.pair, .startOrStop, .keepAwake, .removeService, .deleteData] {
            #expect(entry(plan, id)?.enabled == true && entry(working, id)?.enabled == false, "\(id)")
        }
        #expect(entry(working, .openLog)?.enabled == true && entry(working, .quit)?.enabled == true)
        #expect(entry(working, .quitNote)?.title == "Quit closes this menu only, once this is done.")
        let empty = HubMenuPlan.make(snapshot(loaded: false, config: false, installed: false, read: .notAsked), now: now)
        #expect(entry(empty.whileWorking("Setting up the hub…"), .setUp)?.enabled == false)
    }

    @Test func anUnknownDeviceCountIsNotZero() {
        let unknown = snapshot(read: .answered(status(devices: nil)))
        #expect(HubMenuPlan.devicesLine(unknown) == "Paired devices: unknown")
        #expect(HubMenuPlan.devicesLine(snapshot(read: .answered(status(devices: 0)))) == "0 paired devices")
        #expect(HubMenuPlan.devicesLine(snapshot(read: .answered(status(devices: 1)))) == "1 paired device")
        // No answer, no line: never a zero.
        #expect(HubMenuPlan.devicesLine(snapshot(read: .failed)) == nil)
        #expect(HubMenuPlan.devicesLine(snapshot(read: .checking)) == nil)
        #expect(!titles(HubMenuPlan.make(snapshot(read: .failed), now: now)).contains { $0.contains("paired device") })
    }

    @Test func theLastBackupIsDatedAndANeverBackedUpHubSaysSo() throws {
        func line(_ json: String) throws -> String? {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let text = #"{"version":"1.0.0","hub_url":"https://hub.example.test:8443","lan":true,"running":true,"tls_pin":null,"#
            let status = try decoder.decode(HubStatus.self, from: Data((text + json + "}").utf8))
            return HubMenuPlan.backupLine(snapshot(read: .answered(status)))
        }
        #expect(try line(#""devices_active":1,"last_backup":null"#) == "No backup yet")
        let dated = try line(#""devices_active":1,"last_backup":"2026-06-16T03:15:00Z""#)
        #expect(dated?.hasPrefix("Last backup: ") == true && dated?.contains("2026") == true)
        // A managed hub reports neither its devices nor a backup, and no answer says nothing at all.
        #expect(try line(#""devices_active":null,"last_backup":null"#) == nil)
        #expect(HubMenuPlan.backupLine(snapshot(read: .failed)) == nil)
        let plan = HubMenuPlan.make(snapshot(read: .answered(status())), now: now)
        #expect(titles(plan).contains("No backup yet"))
    }

    @Test func managementElsewhereIsSeparateFromReadiness() {
        let owner = "The hub was installed with trackex-hub setup and runs /opt/trackex-hub, so this app leaves it alone."
        let answering = snapshot(read: .answered(status()), owner: owner)
        let plan = HubMenuPlan.make(answering, now: now)
        #expect(HubMenuPlan.headline(answering) == "Hub answering", "the headline does not mention who manages it")
        #expect(entry(plan, .managed)?.title == "Managed by trackex-hub setup…")
        #expect(entry(plan, .managed)?.detail == owner)
        #expect(entry(plan, .pair)?.enabled == true)
        #expect(entry(plan, .removeService)?.enabled == false && entry(plan, .deleteData)?.enabled == false)
        #expect(entry(plan, .startOrStop) == nil, "no Stop for a service this app does not manage")
        let copy = HubMenuPlan.make(snapshot(read: .failed, owner: "Another copy of Trackex Hub (/Apps/X.app) runs it"), now: now)
        #expect(entry(copy, .managed)?.title == "Managed by Another Copy of Trackex Hub…")
        #expect(entry(copy, .pair)?.enabled == false)
    }

    @Test func aSlowReadSaysItIsCheckingAndAnOldOneIsDated() {
        let answered = snapshot(read: .answered(status()))
        let refreshing = HubMenuPlan.make(answered, refreshing: true, now: now.addingTimeInterval(2))
        #expect(titles(refreshing).contains("Checking again…"))
        #expect(entry(refreshing, .pair)?.enabled == true, "the last answer was good and is said to be rechecked")
        let calm = HubMenuPlan.make(answered, refreshing: false, now: now.addingTimeInterval(10))
        #expect(!titles(calm).contains { $0.hasPrefix("Last checked") || $0.hasPrefix("Checking") })
        let old = HubMenuPlan.make(answered, refreshing: false, now: now.addingTimeInterval(HubMenuPlan.staleAfter + 1))
        #expect(titles(old).contains { $0.hasPrefix("Last checked") })
    }

    @Test func quitSaysItLeavesTheHubAloneAndStopRemoveDeleteStaySeparate() {
        let running = HubMenuPlan.make(snapshot(read: .answered(status())), now: now)
        #expect(entry(running, .quitNote)?.title == "Quit closes this menu only. The hub keeps running.")
        #expect(entry(running, .quit)?.keyEquivalent == "q")
        #expect(entry(running, .startOrStop)?.title == "Stop Hub")
        #expect(entry(running, .removeService)?.title == "Remove Hub Service…")
        #expect(entry(running, .deleteData)?.title == "Delete Hub and Data…")
        let stopped = HubMenuPlan.make(snapshot(loaded: false, read: .notAsked), now: now)
        #expect(entry(stopped, .quitNote)?.title == "Quit closes this menu only. The hub is not running.")
        #expect(entry(stopped, .startOrStop)?.title == "Start Hub")
        let titlesRunning = titles(running)
        #expect(titlesRunning.filter { $0.contains("Quit") }.count == 2)
        #expect(titlesRunning.last == "Quit Trackex Hub")
    }

    @Test func notSetUpOffersSetUpAndNothingToStop() {
        let plan = HubMenuPlan.make(snapshot(loaded: false, config: false, installed: false, read: .notAsked), now: now)
        #expect(entry(plan, .setUp)?.title == "Set Up Hub…")
        #expect(entry(plan, .pair) == nil && entry(plan, .startOrStop) == nil)
    }

    @Test func theFirstOpenBeforeAnyReadClaimsNothing() {
        let plan = HubMenuPlan.make(HubSnapshot(), refreshing: true, now: now)
        #expect(titles(plan).first == "Checking the hub…")
        #expect(entry(plan, .setUp) == nil && entry(plan, .startOrStop) == nil)
        #expect(entry(plan, .pair)?.enabled == false)
    }

    // MARK: Refresh gate

    @Test func oneReadRunsAtATimeAndAnActionSupersedesAnOldOne() {
        var gate = HubRefreshGate()
        let first = gate.begin()
        #expect(first != nil && gate.isRefreshing)
        #expect(gate.begin() == nil, "opening the menu again does not start another read")
        gate.supersede()
        #expect(gate.begin() == nil, "a superseded read still holds the slot until it ends")
        let published = first.map { gate.finish($0) }
        #expect(published == false, "its answer is older than the action")
        #expect(!gate.isRefreshing)
        let second = gate.begin()
        #expect(second != nil)
        #expect(second.map { gate.finish($0) } == true)
    }
}

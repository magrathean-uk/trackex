import Foundation
import MagratheanStats
import Synchronization
import Testing
import TrackexCore
import TrackexHubClient
import TrackexTracking
import TrackexUI
@testable import Trackex

/// A notification centre that keeps what stands in it.
final class StandingAlerts: WatchdogNotificationCentre {
    private let state = Mutex((standing: [String: WatchdogNotification](), scheduled: 0))

    var scheduled: Int { state.withLock { $0.scheduled } }
    func standing(_ identifier: String) -> WatchdogNotification? { state.withLock { $0.standing[identifier] } }

    func schedule(_ notification: WatchdogNotification) async {
        state.withLock {
            $0.standing[notification.identifier] = notification
            $0.scheduled += 1
        }
    }

    func remove(identifiers: [String]) async {
        state.withLock { state in identifiers.forEach { state.standing[$0] = nil } }
    }
}

/// A system that does not accept the first alert it is handed.
private final class RefusingAlerts: WatchdogNotificationCentre {
    let kept = StandingAlerts()
    private let refused = Mutex(false)

    func schedule(_ notification: WatchdogNotification) async { _ = await scheduleReporting(notification) }

    func scheduleReporting(_ notification: WatchdogNotification) async -> WatchdogScheduleResult {
        let first = refused.withLock { refused in
            defer { refused = true }
            return !refused
        }
        if first { return .failed("test 1") }
        await kept.schedule(notification)
        return .scheduled(alertSetting: nil)
    }

    func remove(identifiers: [String]) async { await kept.remove(identifiers: identifiers) }
}

enum AlertCause: CaseIterable { case uploads, pairingEnds, pairingEnded }

/// The alerts about the hub: one for each cause, kept across relaunches, taken back when the cause ends.
@Suite @MainActor struct HubAlertsTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 24 * 3600
    private let centre = StandingAlerts()
    private let defaults = freshDefaults()

    private func alerts(now: Date) -> HubAlerts { HubAlerts(defaults: defaults, centre: centre, now: now) }

    private func credential(expiresAt: Date, atMaxLifetime: Bool) -> HubCredential {
        HubCredential(
            hubURL: URL(string: "https://hub.example.test:8443")!, tlsPin: String(repeating: "a", count: 64), deviceID: UUID(),
            expiresAt: expiresAt, atMaxLifetime: atMaxLifetime)
    }

    @Test func anUnreachableHubIsReportedOnceADayLaterAlsoAfterARelaunch() async {
        let waiting = OutboxStatus(pendingPoints: 12)
        let first = alerts(now: start)
        first.noteUploads(waiting, unreachableSince: start, now: start)
        first.noteUploads(waiting, unreachableSince: start, now: start.addingTimeInterval(60))
        await first.settled()
        #expect(centre.standing(HubAlerts.Identifier.uploads)?.trigger == .after(seconds: day))
        #expect(centre.scheduled == 1 && !first.uploadsOverdue)

        // The relaunched app does not know since when the hub was away, only what was kept.
        let later = start.addingTimeInterval(day + 60)
        let second = alerts(now: later)
        #expect(second.uploadsOverdue, "the badge is there before any upload is tried")
        second.noteUploads(waiting, unreachableSince: nil, now: later)
        await second.settled()
        #expect(centre.scheduled == 1 && second.uploadsOverdue)

        let uploaded = OutboxStatus(pendingPoints: 3, lastUploadAt: later)
        second.noteUploads(uploaded, unreachableSince: nil, now: later)
        await second.settled()
        #expect(centre.standing(HubAlerts.Identifier.uploads) == nil && !second.uploadsOverdue)
    }

    @Test func aPairingThatCannotRenewIsAnnouncedTwoWeeksBeforeItsEnd() async {
        let end = start.addingTimeInterval(20 * day)
        let model = alerts(now: start)
        model.notePairing(.paired(credential(expiresAt: end, atMaxLifetime: false)), now: start)
        await model.settled()
        #expect(centre.scheduled == 0, "it still renews itself")

        for _ in 0..<2 { model.notePairing(.paired(credential(expiresAt: end, atMaxLifetime: true)), now: start) }
        await model.settled()
        #expect(centre.standing(HubAlerts.Identifier.pairingEnds)?.trigger == .after(seconds: 6 * day))
        #expect(centre.scheduled == 1)

        model.notePairing(.paired(credential(expiresAt: end.addingTimeInterval(30 * day), atMaxLifetime: false)), now: start)
        await model.settled()
        #expect(centre.standing(HubAlerts.Identifier.pairingEnds) == nil, "paired again")
    }

    @Test func aRefusedPairingIsAnnouncedOnceAndReplacesTheUploadAlert() async {
        let refused = HubConnectionState.rePairRequired(credential(expiresAt: start, atMaxLifetime: true))
        let model = alerts(now: start)
        model.noteUploads(OutboxStatus(pendingPoints: 1), unreachableSince: start, now: start)
        model.notePairing(refused, now: start)
        await model.settled()
        let relaunched = alerts(now: start)
        relaunched.notePairing(refused, now: start)
        await relaunched.settled()
        #expect(centre.standing(HubAlerts.Identifier.pairingEnded)?.trigger == .immediate)
        #expect(centre.standing(HubAlerts.Identifier.uploads) == nil)
        #expect(centre.scheduled == 2, "one for the uploads, one for the pairing, none after the relaunch")

        model.notePairing(.unpaired, now: start)
        await model.settled()
        #expect(centre.standing(HubAlerts.Identifier.pairingEnded) == nil)
    }

    private func identifier(_ cause: AlertCause) -> String {
        switch cause {
        case .uploads: HubAlerts.Identifier.uploads
        case .pairingEnds: HubAlerts.Identifier.pairingEnds
        case .pairingEnded: HubAlerts.Identifier.pairingEnded
        }
    }

    private func begin(_ cause: AlertCause, in alerts: HubAlerts) {
        let last = credential(expiresAt: start.addingTimeInterval(20 * day), atMaxLifetime: true)
        switch cause {
        case .uploads: alerts.noteUploads(OutboxStatus(pendingPoints: 1), unreachableSince: start, now: start)
        case .pairingEnds: alerts.notePairing(.paired(last), now: start)
        case .pairingEnded: alerts.notePairing(.rePairRequired(last), now: start)
        }
    }

    private func resolve(_ cause: AlertCause, in alerts: HubAlerts) {
        let renewed = credential(expiresAt: start.addingTimeInterval(90 * day), atMaxLifetime: false)
        switch cause {
        case .uploads: alerts.noteUploads(OutboxStatus(pendingPoints: 0), unreachableSince: nil, now: start)
        case .pairingEnds, .pairingEnded: alerts.notePairing(.paired(renewed), now: start)
        }
    }

    @Test(arguments: AlertCause.allCases) func anAlertThatWasNotAcceptedComesOnceAfterARelaunch(cause: AlertCause) async {
        let centre = RefusingAlerts()
        let first = HubAlerts(defaults: defaults, centre: centre, now: start)
        begin(cause, in: first)
        await first.settled()
        #expect(centre.kept.standing(identifier(cause)) == nil)

        let second = HubAlerts(defaults: defaults, centre: centre, now: start)
        second.reconcile(now: start.addingTimeInterval(60))
        second.reconcile(now: start.addingTimeInterval(60))
        await second.settled()
        begin(cause, in: second)
        second.reconcile(now: start.addingTimeInterval(120))
        await second.settled()
        #expect(centre.kept.standing(identifier(cause)) != nil)
        #expect(centre.kept.scheduled == 1, "once accepted it is not handed over again")
        if cause == .uploads {
            #expect(centre.kept.standing(identifier(cause))?.trigger == .after(seconds: day - 60), "still due a day in")
        }

        resolve(cause, in: second)
        second.reconcile(now: start)
        await second.settled()
        #expect(centre.kept.standing(identifier(cause)) == nil && centre.kept.scheduled == 1)
    }

    @Test(arguments: AlertCause.allCases) func anAlertWhoseCauseEndedIsNotTriedAgain(cause: AlertCause) async {
        let centre = RefusingAlerts()
        let first = HubAlerts(defaults: defaults, centre: centre, now: start)
        begin(cause, in: first)
        await first.settled()
        resolve(cause, in: first)

        let second = HubAlerts(defaults: defaults, centre: centre, now: start)
        second.reconcile(now: start)
        await first.settled()
        await second.settled()
        #expect(centre.kept.scheduled == 0)
        #expect(defaults.stringArray(forKey: HubAlerts.pendingKey) == nil)
    }

    @Test func theComingEndShowsOnlyInItsLastTwoWeeks() {
        let end = start.addingTimeInterval(20 * day)
        let last = PairingState.paired(credential(expiresAt: end, atMaxLifetime: true))
        #expect(PairingEnd.near(last, now: start) == nil)
        #expect(PairingEnd.near(last, now: start.addingTimeInterval(6 * day)) == end)
        let renews = PairingState.paired(credential(expiresAt: end, atMaxLifetime: false))
        #expect(PairingEnd.near(renews, now: start.addingTimeInterval(19 * day)) == nil)
        #expect(PairingEnd.near(.unpaired, now: start) == nil)
    }
}

/// Settings opened before the map: where the history came from is read there.
@Suite @MainActor struct HistoryCheckTests {
    private let mapAnswer = HistoryFreshness(
        origin: .hub, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000),
        lastConfirmedAt: Date(timeIntervalSince1970: 1_800_000_000))

    private func history(_ mode: DaysUITestHistory.Mode) -> DaysUITestHistory {
        DaysUITestHistory(base: UnreadHistory(), mode: mode)
    }

    @Test func settingsReadsTheHistoryItselfUntilTheMapReports() async {
        let check = HistoryCheck()
        await check.read(history(.empty))
        #expect(StatusHeadline(OutboxStatus(), history: check.freshness, historyFailure: check.failure).title == "Up to date")
        check.mapReports(mapAnswer)
        await check.read(history(.unreachable))
        #expect(check.freshness == mapAnswer && check.failure == nil, "the map answers now, so nothing is read")
    }

    @Test func aHubThatDoesNotAnswerIsNamed() async {
        let check = HistoryCheck()
        await check.read(history(.unreachable))
        #expect(check.freshness == nil && check.failure == .unreachable)
    }

    @Test func aMapThatWithdrawsItsHistoryTakesTheOlderAnswerWithIt() async {
        let check = HistoryCheck()
        await check.read(history(.empty))
        check.mapReports(nil)
        #expect(check.freshness != nil, "the map has not read anything yet")
        check.mapReports(mapAnswer)
        check.mapReports(nil)
        #expect(check.freshness == nil)
    }
}

private struct UnreadHistory: HistoryReading {
    struct Unused: Error {}
    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> { throw Unused() }
    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> { throw Unused() }
    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> { throw Unused() }
    func clipCircles() async throws -> [ZoneCircle] { [] }
    func invalidate(after target: DeletionTarget) async {}
}

/// The setup statistic and what a launch asks the server.
@Suite struct TelemetryLaunchTests {
    @Test func theSetupWaitsForThePairingAndGoesOnceForEachActivation() {
        var setup = DueSetup()
        let owedBeforeActivation = setup.take(pairingKnown: true)
        #expect(!owedBeforeActivation, "a launch in the background owes none")
        setup.sceneBecameActive()
        let owedBeforePairing = setup.take(pairingKnown: false)
        #expect(!owedBeforePairing)
        let owedOnce = setup.take(pairingKnown: true)
        #expect(owedOnce)
        let owedAgain = setup.take(pairingKnown: true)
        #expect(!owedAgain)
    }

    @Test func aLaunchAsksTheServerOnlyWithoutARecentAnswer() {
        let quiet = TrackexTelemetry.launchSwitchURL(cached: true)
        #expect(quiet.isFileURL && !FileManager.default.fileExists(atPath: quiet.path))
        #expect(TrackexTelemetry.launchSwitchURL(cached: false).scheme == "https")
    }

    /// The usage package drops a value it does not accept without a word, so every value goes through the package here.
    @Test(arguments: [(nil, nil), (0, "0"), (1, "1-7"), (8, "8-30"), (31, "31-365"), (366, ">365")] as [(Int?, String?)])
    func everyValueOfTheSetupReachesTheServer(days: Int?, bucket: String?) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bodies = Mutex<[Data]>([])
        let usage = UsageReporter(
            configuration: .init(
                app: "trackex", appName: "Trackex", websiteID: "test", appVersion: "1.0", directory: directory),
            send: { request in
                bodies.withLock { $0.append(request.httpBody ?? Data()) }
                let url = try #require(request.url)
                let answer = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
                return (Data(), try #require(answer))
            },
            pause: { _ in })
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        usage.daily("setup", TrackexTelemetry.setupData(
            gpxImport: true, watchPaired: false, hubPaired: false, days: days), now: day)
        await usage.sendDue(now: day.addingTimeInterval(2 * 86_400), allowed: true)

        let body = try #require(bodies.withLock { $0 }.first)
        let document = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let payload = try #require(document["payload"] as? [String: Any])
        let data = try #require(payload["data"] as? [String: Any])
        #expect(payload["name"] as? String == "setup")
        #expect(data["gpx_import"] as? Bool == true)
        #expect(data["watch"] as? Bool == false)
        #expect(data["hub"] as? String == "none")
        #expect(data["days"] as? String == bucket)
        #expect(data.count == (days == nil ? 3 : 4))
    }
}

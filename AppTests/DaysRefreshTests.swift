import Foundation
import Testing
import TrackexCore
import TrackexUI
@testable import Trackex

/// Days while a drive uploads: how often it loads, which routes it reads again and which tiles it draws again; and
/// the reason it gives when a read fails.
@MainActor
@Suite struct DaysRefreshTests {
    private let d1 = LocalDay(year: 2026, month: 11, day: 23)!
    private let d2 = LocalDay(year: 2026, month: 11, day: 24)!
    private let old = LocalDay(year: 2025, month: 5, day: 2)!

    private func summary(_ date: LocalDay, metres: Double = 1000) -> DaySummary {
        DaySummary(date: date, distanceMetres: metres, durationSeconds: 600, maxSpeed: 2, pointCount: 10)
    }

    private func track(_ date: LocalDay, end: Double = 10.009) -> DayTrack {
        DayTrack(date: date, lines: [
            TrackLine(
                coordinates: [Coordinate(latitude: 10, longitude: 20), Coordinate(latitude: end, longitude: 20)],
                source: .phone, meanSpeed: 2, visits: 1)
        ])
    }

    private func model(_ history: FakeDaysHistory, offline: Bool = false) -> DaysModel {
        DaysModel(history: history, zones: nil, isOffline: { offline }, today: { d2 })
    }

    private func next<Element: Sendable>(_ stream: AsyncStream<Element>) async -> Element? {
        for await element in stream { return element }
        return nil
    }

    // MARK: Uploads

    /// Many uploads in a minute make one load at once and one when the minute ends.
    @Test func uploadsLoadAtMostOnceAMinuteWithOneTrailingLoad() async {
        let start = ContinuousClock.now
        let (waits, waiting) = AsyncStream<Duration>.makeStream()
        let (ends, end) = AsyncStream<Void>.makeStream()
        let elapsed = Locked(Duration.zero)
        let uploads = DaysUploadRefresh(now: { start + elapsed.value }, sleep: { wait in
            waiting.yield(wait)
            for await _ in ends { return }
        })
        let (loads, loaded) = AsyncStream<Int>.makeStream()
        var count = 0
        let load: @MainActor () async -> Void = {
            count += 1
            loaded.yield(count)
        }
        await uploads.uploaded(load)
        #expect(count == 1, "the first upload loads at once")
        elapsed.mutate { $0 = .seconds(5) }
        await uploads.uploaded(load)
        await uploads.uploaded(load)
        let wait = await next(waits)
        #expect(wait == .seconds(55))
        #expect(count == 1, "nothing is loaded inside the minute")
        elapsed.mutate { $0 = .seconds(60) }
        end.yield()
        _ = await next(loads)
        let second = await next(loads)
        #expect(second == 2, "one load when the minute ends, for every upload inside it")
        elapsed.mutate { $0 = .seconds(121) }
        await uploads.uploaded(load)
        #expect(count == 3, "a minute later the next upload loads at once again")
    }

    /// A year not yet read is read whole; in a held one only the changed days are, unless they are many.
    @Test func onlyTheChangedDaysOfAHeldYearAreRead() {
        let year = (1...20).map { summary(LocalDay(year: 2026, month: 10, day: $0)!) }
        let held = Dictionary(uniqueKeysWithValues: year.map { ($0.date, $0) })
        #expect(DaysModel.tracksToRead(year + [summary(old)], readWith: [:]) == [.year(2026), .year(2025)])
        #expect(DaysModel.tracksToRead(year, readWith: held).isEmpty)
        #expect(DaysModel.tracksToRead(year + [summary(d2), summary(d1), summary(old)], readWith: held)
            == [.day(d2), .day(d1), .year(2025)])
        #expect(DaysModel.tracksToRead(year.map { summary($0.date, metres: 5) }, readWith: held) == [.year(2026)])
    }

    /// The day being recorded gets its new route from one small read; the other tiles stay as they are.
    @Test func anUploadReadsAndRedrawsTodayAlone() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1), summary(d2)]
        history.tracks = [track(d1), track(d2)]
        let days = model(history)
        await days.load()
        await days.thumbnailsSettled()
        let before = days.thumbnailContent
        history.clearTrackPeriods()
        history.index = [summary(d1), summary(d2, metres: 2000)]
        // The hub would answer another route for yesterday too: it is not asked for.
        history.tracks = [track(d1, end: 10.5), track(d2, end: 10.018)]
        await days.load()
        await days.thumbnailsSettled()
        #expect(history.trackPeriods == [.day(d2)])
        #expect(days.thumbnailContent[d1] == before[d1])
        #expect(days.thumbnailContent[d2]?.fragments.first?.points.last?.latitude == 10.018)
    }

    /// The index leaves a day out once and lists it again with the same figures: its route went with the row, so it is
    /// read again. A listed day without a route is covered by the first answer and is not asked for again.
    @Test func aDayListedAgainGetsItsRouteBack() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1), summary(d2)]
        history.tracks = [track(d2)]
        let days = model(history)
        await days.load()
        await days.thumbnailsSettled()
        #expect(days.tracks[d2] != nil && !days.thumbnailUnavailable(summary(d1)))

        history.clearTrackPeriods()
        history.index = [summary(d1)]
        await days.load()
        await days.thumbnailsSettled()
        #expect(days.tracks[d2] == nil && history.trackPeriods.isEmpty)
        history.index = [summary(d1), summary(d2)]
        await days.load()
        await days.thumbnailsSettled()
        #expect(history.trackPeriods == [.day(d2)])
        #expect(days.tracks[d2] != nil && days.thumbnailContent[d2] != nil)

        history.clearTrackPeriods()
        await days.load()
        await days.thumbnailsSettled()
        #expect(history.trackPeriods.isEmpty, "both days are covered")
    }

    /// Coverage is the listed days inside each complete answer, whichever period was asked for.
    @Test func coverageIsTheListedDaysOfTheCompleteAnswers() async {
        let leap = LocalDay(year: 2024, month: 2, day: 29)!, march = LocalDay(year: 2024, month: 3, day: 1)!
        let unlisted = LocalDay(year: 2024, month: 5, day: 5)!
        let listed: Set<LocalDay> = [leap, march, d1, d2, old]
        let history = FakeDaysHistory()
        history.tracks = [track(leap), track(d1)]
        func covered(_ periods: [TrackPeriod]) async -> Set<LocalDay> {
            await DaysTrackReader(history: history).read(periods, listed: listed) { true }.covered
        }
        #expect(await covered([.day(leap)]) == [leap])
        #expect(await covered([.day(march)]) == [march], "a day without a route is covered too")
        #expect(await covered([.day(unlisted)]).isEmpty)
        #expect(await covered([.month(year: 2024, month: 2)]) == [leap])
        #expect(await covered([.year(2024)]) == [leap, march])
        #expect(await covered([.year(2019)]).isEmpty)
        #expect(await covered([.day(d1), .year(2024), .day(old)]) == [d1, leap, march, old])
        #expect(await covered([.all]) == listed)
        history.tracksIncomplete = true
        #expect(await covered([.day(d1), .year(2024)]).isEmpty, "a partial answer covers nothing")
    }

    @Test func onlyChangedTilesAreClippedAgainUntilTheClipChanges() {
        let clip = DaysModel.Clip(circles: [], areas: [])
        let read = Date(timeIntervalSince1970: 1_790_000_000)
        let built = DaysModel.Built(tracks: [d1: track(d1), d2: track(d2)], readAt: [d1: read, d2: read], clip: clip)
        #expect(built.toDraw(since: built, drawn: [d1, d2]).isEmpty)
        #expect(Set(built.toDraw(since: built, drawn: [d1]).keys) == [d2], "a tile that is not there is drawn")
        #expect(Set(built.toDraw(since: nil, drawn: []).keys) == [d1, d2])
        var next = built
        next.tracks[d2] = track(d2, end: 10.018)
        #expect(Set(next.toDraw(since: built, drawn: [d1, d2]).keys) == [d2])
        next = built
        next.readAt[d1] = read.addingTimeInterval(60)
        #expect(Set(next.toDraw(since: built, drawn: [d1, d2]).keys) == [d1], "a deletion is cut by the time of the read")
        next = built
        next.clip.circles = [ZoneCircle(centre: Coordinate(latitude: 10, longitude: 20), radiusMetres: 100)]
        #expect(Set(next.toDraw(since: built, drawn: [d1, d2]).keys) == [d1, d2], "a new zone cuts every day")
    }

    /// The kept summary follows the index and the date.
    @Test func theSummaryIsWorkedOutAgainForANewIndexOrDate() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1)]
        let days = model(history)
        await days.load()
        #expect(days.summary(today: d2).thisMonth.days == 1)
        #expect(days.summary(today: LocalDay(year: 2026, month: 12, day: 1)!).thisMonth.days == 0)
        history.index = [summary(d1), summary(d2)]
        await days.load()
        #expect(days.summary(today: d2).thisMonth.days == 2)
    }

    // MARK: Why a read failed

    @Test(arguments: [
        (HubError.server(status: 503, code: "history_busy"), "Hub catching up", false),
        (HubError.server(status: 500, code: nil), "Hub unreachable", false),
        (HubError.unreachable, "Hub unreachable", false),
        (HubError.malformedReply, "Days unavailable", false),
        (HubError.unauthorized, "Pairing needed", true)
    ])
    func aFailedReadNamesItsReason(error: HubError, title: String, needsPairing: Bool) async {
        let history = FakeDaysHistory()
        history.daysError = error
        // An older hub's windows carry the reason too.
        for refuses in [false, true] {
            history.refuseLongRanges = refuses
            let days = model(history)
            await days.load()
            let message = DaysStateText.unavailable(offline: days.offline, cause: days.cacheCause, held: days.held)
            #expect(days.phase == .failed)
            #expect(message.title == title)
            #expect(message.needsPairing == needsPairing)
        }
    }

    /// Rows already on screen stay, with the reason in the saved-days notice.
    @Test func keptRowsNameTheReasonOfTheFailedRead() async {
        let history = FakeDaysHistory()
        history.index = [summary(d1)]
        let days = model(history)
        await days.load()
        history.daysError = .server(status: 503, code: "history_busy")
        await days.load()
        #expect(days.isSaved && days.days.count == 1)
        #expect(DaysStateText.savedReason(days.cacheCause, offline: days.offline) == "Hub catching up")
        history.daysError = .malformedReply
        await days.load()
        #expect(DaysStateText.savedReason(days.cacheCause, offline: days.offline) == "Could not be refreshed")
        history.daysError = nil
        await days.load()
        #expect(!days.isSaved && days.cacheCause == nil)
    }

    /// The system can report that there is no network after the read has failed: the wording follows it.
    @Test func offlineIsReadWhenItIsShown() async {
        let history = FakeDaysHistory()
        history.daysError = .unreachable
        let offline = Locked(false)
        let days = DaysModel(history: history, zones: nil, isOffline: { offline.value }, today: { d2 })
        await days.load()
        #expect(DaysStateText.unavailable(offline: days.offline, cause: days.cacheCause).title == "Hub unreachable")
        offline.mutate { $0 = true }
        #expect(DaysStateText.unavailable(offline: days.offline, cause: days.cacheCause).title == "Offline")
    }

    /// Withheld history says what the owner can do about it, and offers the pairing where that is it.
    @Test func heldHistoryNamesItsReason() {
        let pairing = DaysStateText.unavailable(offline: false, held: HistoryHeld(cause: .unauthorized))
        #expect(pairing.title == "History is held" && pairing.needsPairing)
        #expect(pairing.detail == HistoryHeld(cause: .unauthorized).detail)
        let away = DaysStateText.unavailable(offline: true, held: HistoryHeld(cause: .unreachable))
        #expect(away.title == "History is held" && !away.needsPairing)
        #expect(away.detail == HistoryHeld(cause: .unreachable).detail)
        #expect(DaysStateText.unavailable(offline: false, held: HistoryHeld(cause: nil)).symbol == "lock.shield")
    }
}

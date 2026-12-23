import Foundation
import Testing
import TrackexCore
import TrackexHubClient
@testable import TrackexE2E
@testable import TrackexStore

/// Issues #276 and #280: a hub copy made before a confirmed deletion is put back in place of the live database,
/// with a real loopback hub and the real phone store and outbox. The restored copy is a historical copy: the phone
/// repeats the deletion and sends what it still stores of the history recorded after the copy.
///
/// `TRACKEX_TEST_HUB_BINARY` is the hub under test. A current hub must send a store mark. For an older hub that sends
/// none, set `TRACKEX_TEST_HUB_IS_OLD=1`: it must behave as the guide says an older hub does.
/// `TRACKEX_TEST_OLD_HUB_BINARY` (a published 1.0.2) enables the upgrade-order case. Neither is a skip in a run that
/// records them: the lead's record names the cases that ran.
@Suite struct HubRestoreHostTests {
    private static var hubBinary: String? { ProcessInfo.processInfo.environment["TRACKEX_TEST_HUB_BINARY"] }
    private static var oldHubBinary: String? { ProcessInfo.processInfo.environment["TRACKEX_TEST_OLD_HUB_BINARY"] }
    private static var hubIsOld: Bool { ProcessInfo.processInfo.environment["TRACKEX_TEST_HUB_IS_OLD"] == "1" }

    /// What one history read saw: the day counts, the hub's store mark if it sent one, and whether the phone took the
    /// mark as a restore and repaired.
    private struct ReadResult {
        let counts: [String: Int]
        let mark: HubStoreMark?
        let repaired: Bool
    }

    /// Reads `GET /v1/days` the way a history read does and hands the reply's mark to the store.
    private func read(_ phone: Phone) async throws -> ReadResult {
        let started = Date()
        let marks = HubStoreMarks()
        let counts = try await HubStoreMarks.$current.withValue(marks) { try await hubDayCounts(phone.client) }
        guard let mark = marks.latest else { return ReadResult(counts: counts, mark: nil, repaired: false) }
        return ReadResult(counts: counts, mark: mark, repaired: try await phone.store.repairAfterRestore(mark, requestedAt: started))
    }

    /// Whether the hub sends a store mark; one that a current hub leaves out fails the test instead of passing as old.
    private func readsTheExpectedMark(_ phone: Phone) async throws -> Bool {
        let marked = try await read(phone).mark != nil
        try #require(marked != Self.hubIsOld,
                     "a current hub sends Trackex-Store-Mark; set TRACKEX_TEST_HUB_IS_OLD=1 only for a hub from before it")
        return marked
    }

    private func newHub(_ binary: String, _ work: URL) throws -> ScratchHub {
        try ScratchHub(binary: URL(fileURLWithPath: binary), directory: work.appendingPathComponent("hub"))
    }

    private func backup(_ hub: ScratchHub, into folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = try run(hub.binary.path, ["--config", hub.config.path, "backup", "--out", folder.path])
        let copy = URL(fileURLWithPath: path.trimmingCharacters(in: .whitespacesAndNewlines))
        try #require(try sqlite(copy, "PRAGMA integrity_check") == [["ok"]])
        return copy
    }

    private func hubDays(_ hub: ScratchHub) throws -> [String: Int] {
        Dictionary(uniqueKeysWithValues: try sqlite(hub.database, "SELECT day, COUNT(*) FROM points GROUP BY day")
            .map { ($0[0], Int($0[1]) ?? -1) })
    }

    private func schemaVersion(_ hub: ScratchHub) throws -> Int {
        try sqlite(hub.database, "PRAGMA user_version").first?.first.flatMap { Int($0) } ?? 0
    }

    /// The same hub binary before and after: delete a day, restore the pre-delete copy, read, flush.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRACKEX_TEST_HUB_BINARY"] != nil))
    func aPreDeleteCopyRestoredInPlaceHasItsDeletionSentAgain() async throws {
        let binary = try #require(Self.hubBinary)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-restore-\(UUID())")
        defer { try? FileManager.default.removeItem(at: work) }
        let hub = try newHub(binary, work)
        defer { hub.stop() }
        try hub.start()
        let phone = try Phone(directory: work.appendingPathComponent("phone"))
        _ = try await phone.client.pair(hub.invite(), deviceName: "restore fixture")

        let kept = Track.points(day: 0, count: 3, step: 20)
        let doomed = Track.points(day: 1, count: 3, step: 20)
        let later = Track.points(day: 2, count: 3, step: 20)
        let doomedDay = doomed[0].day.description, laterDay = later[0].day.description
        try #require(try await phone.record(kept + doomed) == 6)
        await phone.outbox.flush(trigger: .relaunch)
        try #require(try hubDays(hub) == [kept[0].day.description: 3, doomedDay: 3])

        // The phone has read the hub once, so it holds the hub's mark before anything is deleted.
        let marked = try await readsTheExpectedMark(phone)
        let preDelete = try backup(hub, into: work.appendingPathComponent("backups"))

        _ = try await phone.coordinator.delete(.day(doomed[0].day))
        await phone.outbox.flush(trigger: .relaunch)
        try #require(try hubDays(hub)[doomedDay] == nil)
        // Input accepted after the deletion, and after the copy.
        try #require(try await phone.record(later) == 3)
        await phone.outbox.flush(trigger: .relaunch)
        try #require(try sqlite(hub.database, "SELECT device_id, ts_ms, source, day FROM points ORDER BY 1, 2, 3, 4").count == 6)
        hub.stop()

        // The original database is kept untouched aside, then the copy goes in its place.
        let original = work.appendingPathComponent("original-kept.sqlite")
        try FileManager.default.copyItem(at: hub.database, to: original)
        try hub.replaceDatabase(with: preDelete)
        try hub.start()
        // The restored copy is the hazard: the deleted day is back and the later input is not there.
        #expect(try hubDays(hub)[doomedDay] == 3)
        #expect(try hubDays(hub)[laterDay] == nil)

        try await Task.sleep(for: .milliseconds(50))
        let afterRestore = try await read(phone)
        if marked {
            #expect(afterRestore.repaired, "a lower store mark must read as a restore")
            #expect(try await phone.store.pendingDeletes().count == 1)
            await phone.outbox.flush(trigger: .relaunch)
            #expect(try await phone.outbox.status().queuedOperations == 0)
            #expect(try hubDays(hub)[doomedDay] == nil, "the deletion reached the restored hub again")
            #expect(try await hubDayCounts(phone.client)[doomedDay] == nil)
            #expect(try await hubTrackLines(phone.client, doomed[0].day, level: 3) == .complete([]))
            #expect(try hubDays(hub)[kept[0].day.description] == 3)
            // The phone still holds what it recorded after the copy, and the same flush sent it again.
            #expect(try hubDays(hub)[laterDay] == 3)
            #expect(try sqlite(phone.database, "SELECT COUNT(*) FROM point WHERE day = '\(laterDay)'") == [["3"]])
        } else {
            // An older hub sends no mark: nothing is repaired and the deleted day stays visible on the hub.
            #expect(afterRestore.repaired == false)
            #expect(try await phone.store.pendingDeletes().isEmpty)
            #expect(try hubDays(hub)[doomedDay] == 3, "an older hub is documented to return the deleted day")
        }

        try await expectNewInputSurvivesARestart(phone: phone, hub: hub, work: work)
        // The original is untouched by all of this.
        #expect(try sqlite(original, "SELECT COUNT(*) FROM points") == [["6"]])
    }

    /// New input after the restore is accepted, survives a restart, and a fresh phone sees the same hub.
    private func expectNewInputSurvivesARestart(phone: Phone, hub: ScratchHub, work: URL) async throws {
        let fresh = Track.points(day: 3, count: 2, step: 20)
        try #require(try await phone.record(fresh) == 2)
        await phone.outbox.flush(trigger: .relaunch)
        #expect(try await phone.outbox.status().pendingPoints == 0)
        let expected = try hubDays(hub)
        hub.stop()
        try hub.start()
        #expect(try hubDays(hub) == expected)
        #expect(expected[fresh[0].day.description] == 2)
        let reader = try Phone(directory: work.appendingPathComponent("fresh-reader"))
        _ = try await reader.client.pair(hub.invite(), deviceName: "fresh reader")
        #expect(try await hubDayCounts(reader.client) == expected)
        #expect(try sqlite(hub.database, "PRAGMA foreign_key_check").isEmpty)
    }

    /// Upgrade order: the phone confirms a deletion with a 1.0.2 hub (no mark, schema 19), the hub is upgraded in
    /// place to the build under test (a later schema, a new mark), and the schema 19 copy from before the deletion is
    /// then restored. The copy migrates again and carries a new instance, which the phone must read as a restore.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRACKEX_TEST_HUB_BINARY"] != nil
                   && ProcessInfo.processInfo.environment["TRACKEX_TEST_OLD_HUB_BINARY"] != nil))
    func aSchema19CopyRestoredUnderTheNewHubGetsADifferentMark() async throws {
        let candidate = try #require(Self.hubBinary), old = try #require(Self.oldHubBinary)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-restore-up-\(UUID())")
        defer { try? FileManager.default.removeItem(at: work) }
        let hub = try newHub(old, work)
        defer { hub.stop() }
        try hub.start()
        let phone = try Phone(directory: work.appendingPathComponent("phone"))
        _ = try await phone.client.pair(hub.invite(), deviceName: "upgrade fixture")
        let kept = Track.points(day: 0, count: 3, step: 20), doomed = Track.points(day: 1, count: 3, step: 20)
        let doomedDay = doomed[0].day.description
        try #require(try await phone.record(kept + doomed) == 6)
        await phone.outbox.flush(trigger: .relaunch)
        try #require(try await read(phone).mark == nil, "a 1.0.2 hub sends no store mark")
        let schema19 = try backup(hub, into: work.appendingPathComponent("backups"))
        try #require(try sqlite(schema19, "PRAGMA user_version") == [["19"]])

        _ = try await phone.coordinator.delete(.day(doomed[0].day))
        await phone.outbox.flush(trigger: .relaunch)
        try #require(try hubDays(hub)[doomedDay] == nil)
        hub.stop()

        // The upgrade: the build under test migrates the live database and gives it a mark.
        hub.switchBinary(to: URL(fileURLWithPath: candidate))
        try hub.start()
        try #require(try schemaVersion(hub) > 19)
        try await Task.sleep(for: .milliseconds(50))
        let upgraded = try await read(phone)
        let upgradedMark = try #require(upgraded.mark)
        #expect(upgraded.repaired == false, "the first mark the phone sees is only recorded")
        #expect(upgraded.counts[doomedDay] == nil)
        hub.stop()

        // The schema 19 copy is restored in place and migrates on start.
        try hub.replaceDatabase(with: schema19)
        try hub.start()
        try #require(try schemaVersion(hub) > 19)
        #expect(try hubDays(hub)[doomedDay] == 3, "the restored copy brings the deleted day back")
        try await Task.sleep(for: .milliseconds(50))
        let restored = try await read(phone)
        #expect(try #require(restored.mark).instance != upgradedMark.instance, "the copy was given a new instance")
        #expect(restored.repaired)
        await phone.outbox.flush(trigger: .relaunch)
        #expect(try hubDays(hub)[doomedDay] == nil)
        #expect(try await hubDayCounts(phone.client)[doomedDay] == nil)
        #expect(try hubDays(hub)[kept[0].day.description] == 3)
        #expect(try sqlite(hub.database, "PRAGMA foreign_key_check").isEmpty)
    }
}

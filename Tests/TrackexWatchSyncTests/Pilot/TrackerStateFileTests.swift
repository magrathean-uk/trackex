import Foundation
import Testing
import TrackexCore
import TrackexWatchSync

/// The watch tracker's state file, from the app's linked source: an older or newer file keeps the armed
/// state, and a file that cannot be decoded is moved aside rather than written over.
@Suite struct TrackerStateFileTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tracker-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private let zone = ZoneCircle(centre: Coordinate(latitude: 50, longitude: 10), radiusMetres: 150)

    /// An armed watch with every member set.
    private func fullSnapshot() -> TrackerSnapshot {
        var snapshot = TrackerSnapshot()
        _ = snapshot.policy.handle(.arm, at: Date(timeIntervalSince1970: 1_781_604_000))
        snapshot.phoneZones = [zone]
        snapshot.appliedConfigVersion = 4
        snapshot.boot = BootRecord(id: "boot-1", bootTime: 1_781_000_000)
        _ = snapshot.zoneSleep.update(coordinate: zone.centre, accuracy: 10, zones: snapshot.zones)
        snapshot.filterState = StoredFilterState(ZoneFilterState(previousRaw: watchPoint(0, lat: 51), held: watchPoint(0, lat: 51)))
        snapshot.reArm.begin()
        snapshot.motionAnchor = MotionAnchor(latitude: 51, longitude: 10)
        snapshot.phonePosition = MotionAnchor(latitude: 52, longitude: 10)
        snapshot.outingID = "outing-1"
        return snapshot
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// `object` written as the state file and loaded as at launch.
    private func load(_ object: [String: Any]) throws -> TrackerSnapshot {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("tracker-state.json")
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        guard case let .loaded(loaded) = TrackerStateFile(url: url).load() else {
            Issue.record("the state file did not load")
            throw ScriptedFailure()
        }
        return loaded
    }

    /// Any member but the policy may be missing from an older file, alone or with all the others. A new member belongs
    /// in this list, with a fallback in `TrackerSnapshot`.
    @Test func aFileWithoutTheNewerMembersKeepsTheArmedState() throws {
        let snapshot = fullSnapshot()
        let current = try object(JSONEncoder().encode(snapshot))
        let members = Set(current.keys).subtracting(["policy"])
        #expect(members == [
            "phoneZones", "appliedConfigVersion", "boot", "zoneSleep", "filterState", "reArm", "motionAnchor", "phonePosition",
            "outingID"
        ])
        for member in members.sorted() {
            var older = current
            older.removeValue(forKey: member)
            #expect(try load(older).policy == snapshot.policy, "without \(member)")
        }

        let whole = try load(current)
        #expect(whole.motionAnchor == snapshot.motionAnchor && whole.phonePosition == snapshot.phonePosition)
        #expect(whole.filterState == snapshot.filterState && whole.zoneSleep == snapshot.zoneSleep)

        let oldest = try load(current.filter { $0.key == "policy" })
        #expect(oldest.policy.state == .dormant)
        #expect(oldest.phoneZones.isEmpty && oldest.zoneSleep == ZoneSleepTracker())
        #expect(oldest.filterState == StoredFilterState() && oldest.reArm == ReArmEpisode())
        #expect(oldest.appliedConfigVersion == nil && oldest.boot == nil && oldest.outingID == nil)
        #expect(oldest.motionAnchor == nil && oldest.phonePosition == nil)
    }

    /// Positions inside a zone stay in memory only: they are not written, and a file that already holds them (from an
    /// older build, or from before the zone was made) loses them when it is read.
    @Test func positionsInsideAZoneAreNeitherWrittenNorReadBack() throws {
        var held = watchPoint(0, lat: 50.00056)
        held.longitude = 10.00067
        var snapshot = TrackerSnapshot()
        snapshot.motionAnchor = MotionAnchor(latitude: 50.00012, longitude: 10.00023)
        snapshot.phonePosition = MotionAnchor(latitude: 50.00034, longitude: 10.00045)
        snapshot.filterState = StoredFilterState(ZoneFilterState(previousRaw: held, held: held))
        let inside = ["50.00012", "10.00023", "50.00034", "10.00045", "50.00056", "10.00067"]
        func found(in data: Data) -> [String] {
            let text = String(bytes: data, encoding: .utf8) ?? ""
            return inside.filter { text.contains($0) }
        }
        func expectNoPosition(_ loaded: TrackerSnapshot) {
            #expect(loaded.phoneZones == [zone])
            #expect(loaded.motionAnchor == nil && loaded.phonePosition == nil && loaded.filterState.held == nil)
            #expect(loaded.filterState.previousRaw?.coordinate == zone.centre && loaded.filterState.previousRawInside)
        }

        let withoutZone = try JSONEncoder().encode(snapshot)
        #expect(found(in: withoutZone) == inside, "no zone covers them yet")

        snapshot.phoneZones = [zone]
        let withZone = try JSONEncoder().encode(snapshot)
        #expect(found(in: withZone).isEmpty)
        expectNoPosition(try load(object(withZone)))

        var older = try object(withoutZone)
        older["phoneZones"] = try object(withZone)["phoneZones"]
        expectNoPosition(try load(older))
    }

    @Test func beforeTheFirstContextTheThresholdIsThePhonesDefault() {
        #expect(TrackerSnapshot().policy.staleAfter == TimeInterval(PilotSettings.defaultStaleAfterSeconds))
    }

    @Test func anUndecodableFileIsMovedAsideAndAMissingOneIsFresh() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("tracker-state.json")
        guard case .missing = TrackerStateFile(url: url).load() else {
            Issue.record("a missing file is not reported as missing")
            return
        }
        try Data(#"{"policy": 7}"#.utf8).write(to: url)
        guard case let .setAside(_, movedTo) = TrackerStateFile(url: url).load() else {
            Issue.record("an undecodable file was not set aside")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: movedTo.path))
    }
}

import Foundation
import Testing
import TrackexCore
@testable import TrackexStore

/// The accuracy rule on the store's paths: phone, Watch and import, across a reopened store (#164).
@Suite struct ZoneClearanceAdmissionTests {
    /// Covers 400 m to 600 m north.
    private let circle = ZoneCircle(centre: Coordinate(latitude: north(500), longitude: baseLon), radiusMetres: 100)

    private func save(_ store: PhoneStore) async throws {
        try await store.zoneStore.save(Zone(id: UUID(), name: "Synthetic", circle: circle))
    }

    @Test(arguments: [PointSource.phone, .watch, .health])
    func anUncertainFixIsNeverPersistedAndItsBreakSurvivesAReopen(source: PointSource) async throws {
        let database = try TempDatabase()
        func origin(_ seq: Int) -> PointOrigin {
            switch source {
            case .watch: watchOrigin(seq)
            case .health: .health(routeID: "synthetic")
            default: .phone
            }
        }
        let fixes = [300.0, 399, 300].enumerated().map {
            makePoint(Double($0.offset) * 10, metresNorth: $0.element, source: source)
        }
        do {
            let store = try database.open()
            try await save(store)
            _ = try await store.pointSink.commit([fixes[0]], origin: origin(1), endOfStream: false)
            _ = try await store.pointSink.commit([fixes[1]], origin: origin(2), endOfStream: false)
        }
        let store = try database.open()
        let stream = GRDBPointSink.streamKey(origin(3))
        let state = try await store.writer.read { db in try FilterStateRows.load(stream, db) }
        #expect(state.previousRaw == nil && state.held == nil && state.previousRawInside)

        _ = try await store.pointSink.commit([fixes[2]], origin: origin(3), endOfStream: true)
        let points = try await store.pendingPoints()
        #expect(points.map(\.timestamp) == [fixes[0].timestamp, fixes[2].timestamp])
        #expect(points.map(\.breakBefore) == [false, true])
    }

    @Test func anImportWithoutAccuracyKeepsItsRecordedPositions() async throws {
        let store = try PhoneStore.inMemory()
        try await save(store)
        var fix = makePoint(0, metresNorth: 399, source: .gpx)
        fix.horizontalAccuracy = -1
        _ = try await store.pointSink.commit([fix], origin: .gpx(routeID: "synthetic"), endOfStream: true)
        #expect(try await store.pendingPoints().map(\.timestamp) == [fix.timestamp])
    }
}

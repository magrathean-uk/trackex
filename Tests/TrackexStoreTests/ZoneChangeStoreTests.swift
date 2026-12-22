import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct ZoneChangeStoreTests {
    @Test func crossingTheDateLineKeepsBothDaysAndUploadOrder() async throws {
        let store = try PhoneStore.inMemory()
        var first = makePoint(0)
        first.utcOffsetMinutes = 840
        var second = makePoint(120, metresNorth: 360)
        second.utcOffsetMinutes = -600
        let receipt = try await store.pointSink.commit([first, second], origin: .phone, endOfStream: true)
        #expect(receipt.stored == 2)
        #expect(try await store.pendingPoints(on: day2).map(\.timestamp) == [first.timestamp])
        #expect(try await store.pendingPoints(on: day1).map(\.timestamp) == [second.timestamp])
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        let upload = try await store.batchUpload(batch.id)
        #expect(upload.map(\.timestamp) == [first.timestamp, second.timestamp])
        #expect(upload.map(\.utcOffsetMinutes) == [840, -600])
        try await store.acknowledgeBatch(batch.id)
        #expect(try await store.pendingPoints().isEmpty)
    }
}

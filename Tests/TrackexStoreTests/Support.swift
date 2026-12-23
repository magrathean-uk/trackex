import Foundation
import GRDB
import Synchronization
import TrackexCore
@testable import TrackexStore

/// 2026-03-01T12:00:00Z.
let noonDay1: TimeInterval = 1_772_366_400
let day1 = LocalDay("2026-03-01")!
let day2 = LocalDay("2026-03-02")!

/// Synthetic positions in open ocean, far from any real place.
let baseLat = 10.0
let baseLon = -30.0

/// Metres north of the base point, in degrees of latitude.
func north(_ metres: Double) -> Double { baseLat + metres / Contract.earthRadiusMetres * 180 / .pi }

func makePoint(
    _ seconds: TimeInterval, metresNorth: Double = 0, source: PointSource = .phone, event: PointEvent? = nil
) -> Point {
    Point(
        timestamp: Date(timeIntervalSince1970: noonDay1 + seconds), utcOffsetMinutes: 0,
        latitude: north(metresNorth), longitude: baseLon, altitude: 100, horizontalAccuracy: 5,
        speed: 1.5, course: 0, source: source, event: event)
}

/// A track walking north, one point every 10 s and 15 m.
func track(from start: TimeInterval, count: Int, startMetres: Double = 0, source: PointSource = .phone) -> [Point] {
    (0..<count).map { makePoint(start + Double($0) * 10, metresNorth: startMetres + Double($0) * 15, source: source) }
}

final class TestClock: Sendable {
    private let value: Mutex<Date>

    init(_ date: Date = Date(timeIntervalSince1970: noonDay1)) { value = Mutex(date) }

    var now: Date { value.withLock { $0 } }

    func set(_ date: Date) { value.withLock { $0 = date } }

    var function: @Sendable () -> Date { { [self] in now } }
}

/// A database file in its own temporary directory, removed when the value is released.
final class TempDatabase {
    let directory: URL
    var path: String { directory.appendingPathComponent("trackex.sqlite").path }

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trackex-store-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func open(clock: TestClock = TestClock(), fault: (@Sendable (StoreStep) throws -> Void)? = nil) throws -> PhoneStore {
        try PhoneStore(path: path, clock: clock.function, fault: fault)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

extension PhoneStore {
    /// The gaps a batch would carry, read without handing it off.
    func watchPrivacyGapsForBatch(_ id: Int64) async throws -> [WatchPrivacyGap] {
        try await writer.read { db in try WatchPrivacyGapRows.pending(for: Self.batchRows(id, db), db) }
    }
}

struct InjectedAbort: Error, Equatable {
    let step: StoreStep
}

/// Records whether the injected abort fired, so a test cannot pass by never reaching its step.
final class FaultProbe: Sendable {
    private let fired = Mutex<Bool>(false)
    let target: StoreStep

    init(_ target: StoreStep) { self.target = target }

    var didFire: Bool { fired.withLock { $0 } }

    var hook: @Sendable (StoreStep) throws -> Void {
        { [self] step in
            guard step == target else { return }
            fired.withLock { $0 = true }
            throw InjectedAbort(step: step)
        }
    }
}

let watchInstall = UUID(uuidString: "6F1C2B9A-3D4E-4F50-8A61-7B2C3D4E5F60")!

func watchOrigin(_ seq: Int, install: UUID = watchInstall) -> PointOrigin {
    .watch(WatchBatchKey(installID: install, seq: seq))
}

import Foundation
import Synchronization
import TrackexCore
import TrackexStore

enum TimelineFixtures {
    /// `Tests/TrackexImportTests/Fixtures/timeline`, found from this file so no resource bundle is needed.
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/timeline", isDirectory: true)
    static var records: URL { directory.appendingPathComponent("records.json") }
    static var semantic: URL { directory.appendingPathComponent("semantic.json") }

    /// Metres north of the open-ocean base point (10, -30), in degrees of latitude.
    static func north(_ metres: Double) -> Double { 10.0 + metres / Contract.earthRadiusMetres * 180 / .pi }

    /// The zone the fixtures are checked against: 20 m around the point 45 m north.
    static let zone = ZoneCircle(centre: Coordinate(latitude: north(45), longitude: -30), radiusMetres: 20)
}

/// A temporary directory removed when the value is released.
final class TempDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trackex-timeline-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func file(_ name: String, _ text: String) throws -> URL {
        let target = url.appendingPathComponent(name)
        try Data(text.utf8).write(to: target)
        return target
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// A sink that keeps nothing but counts and the largest resident footprint seen at a commit.
final class CountingSink: PointSink {
    private struct State {
        var points = 0
        var commits = 0
        var peakFootprint: UInt64 = 0
        var origins: [PointOrigin] = []
    }

    private let state = Mutex(State())

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let footprint = Self.footprint()
        state.withLock {
            $0.points += points.count
            $0.commits += 1
            $0.peakFootprint = max($0.peakFootprint, footprint)
            if $0.origins.count < 4 { $0.origins.append(origin) }
        }
        return PointSinkReceipt(stored: points.count)
    }

    func ackedSeq(installID: UUID) async throws -> Int { 0 }

    var points: Int { state.withLock { $0.points } }
    var commits: Int { state.withLock { $0.commits } }
    var peakFootprint: UInt64 { state.withLock { $0.peakFootprint } }

    /// Physical footprint of this process in bytes.
    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }
}

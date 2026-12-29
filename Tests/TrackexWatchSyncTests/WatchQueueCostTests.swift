import Darwin
import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexWatchSync

/// #90: what one append costs with 0, 5 and 500 sealed batches waiting. Opt-in (`TRACKEX_QUEUE_BENCH=1`), run alone.
/// It prints figures and asserts no time or memory, only that each series did the work it names. Synthetic points,
/// `MemoryPersistence`: a "write" is one call to the persistence, and no file is touched.
///
/// It uses only what the queue offered before appends saved the main value alone, so the same file measures both.
///
/// - `ns`: wall time per operation, median (lowest to highest) of the rounds, with no allocation hook installed.
/// - `allocations` and `requested_bytes`: cumulative per operation, every heap allocation and reallocation in the
///   process while the operations ran, freed or not, at the size asked for. Counted in separate rounds.
/// - `heap_delta_bytes` and `heap_delta_blocks`: live heap after one round's operations less before them. Not
///   cumulative and not a peak. Temporary allocations do not show in it.
/// - Peak memory is not measured: the process high-water marks cannot be reset between series.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TRACKEX_QUEUE_BENCH"] == "1"))
struct WatchQueueCostTests {
    private static let operations = 100
    private static let timedRounds = 9
    private static let countedRounds = 3

    private enum Series: String, CaseIterable {
        case pending = "pending-append"
        case checkpoint = "checkpoint-only"
        /// Neither writes nor commits: the floor that the harness and the actor call cost.
        case unchanged = "unchanged-checkpoint"

        var writesPerOperation: Int { self == .unchanged ? 0 : 1 }
    }

    /// Built before anything is measured, so making them is not counted.
    private struct Inputs {
        let points = (0..<operations).map { [watchPoint(10_000 + $0)] }
        let states = [20_000, 20_001].map {
            ZoneFilterState(previousRaw: watchPoint($0), previousRawInside: false, held: watchPoint($0))
        }
    }

    private struct Sample {
        var nanoseconds = 0.0
        var heapBytes = 0
        var heapBlocks = 0
        var allocations = 0
        var requestedBytes = 0
    }

    @Test(arguments: [0, 5, 500])
    func costOfAnAppend(batches: Int) async throws {
        let persistence = MemoryPersistence()
        let seed = try WatchBatchQueue(persistence: persistence)
        for second in 0..<batches {
            try await seed.append([watchPoint(second)])
            try await seed.seal()
        }
        let main = try #require(try persistence.load())
        let inputs = Inputs()
        let counts = AllocationCounter()

        for series in Series.allCases {
            _ = try await round(series, main, persistence, inputs, nil)
            var timed: [Sample] = []
            for _ in 0..<Self.timedRounds {
                timed.append(try await round(series, main, persistence, inputs, nil))
            }
            var counted: [Sample] = []
            if let counts {
                for _ in 0..<Self.countedRounds {
                    counted.append(try await round(series, main, persistence, inputs, counts))
                }
            }
            let operations = Double(Self.operations)
            let times = timed.map { $0.nanoseconds / operations }.sorted()
            let allocations = counted.isEmpty
                ? "unavailable" : String(format: "%.1f", Double(median(counted.map(\.allocations))) / operations)
            let requested = counted.isEmpty
                ? "unavailable" : String(format: "%.0f", Double(median(counted.map(\.requestedBytes))) / operations)
            print([
                "QUEUE_BENCH", "batches=\(batches)", "series=\(series.rawValue)", "operations=\(Self.operations)",
                String(format: "ns=%.0f (%.0f to %.0f)", times[times.count / 2], times[0], times[times.count - 1]),
                "allocations=\(allocations)", "requested_bytes=\(requested)",
                "heap_delta_bytes=\(median(timed.map(\.heapBytes)))",
                "heap_delta_blocks=\(median(timed.map(\.heapBlocks)))",
                "main_writes=\(series.writesPerOperation * Self.operations)", "batch_writes=0"
            ].joined(separator: " "))
        }
    }

    /// One series of operations on a queue reopened from the same stored values, so every round does the same work.
    private func round(
        _ series: Series, _ main: Data, _ persistence: MemoryPersistence, _ inputs: Inputs, _ counts: AllocationCounter?
    ) async throws -> Sample {
        persistence.setMain(main)
        let queue = try WatchBatchQueue(persistence: persistence)
        if series == .unchanged { try await queue.append([], filterState: inputs.states[0]) }
        let sealed = await queue.unacknowledgedSeqs.count
        let writes = (main: persistence.mainWrites, batch: persistence.batchWrites)

        var sample = Sample()
        let before = heap()
        counts?.start()
        defer { counts?.stop() }
        let start = ContinuousClock.now
        for index in 0..<Self.operations {
            switch series {
            case .pending: try await queue.append(inputs.points[index])
            case .checkpoint: try await queue.append([], filterState: inputs.states[index % 2])
            case .unchanged: try await queue.append([], filterState: inputs.states[0])
            }
        }
        let elapsed = ContinuousClock.now - start
        if let counts {
            counts.stop()
            (sample.allocations, sample.requestedBytes) = counts.totals
        }
        let after = heap()

        sample.nanoseconds = Double(elapsed.components.seconds) * 1e9 + Double(elapsed.components.attoseconds) / 1e9
        sample.heapBytes = after.bytes - before.bytes
        sample.heapBlocks = after.blocks - before.blocks

        #expect(persistence.mainWrites - writes.main == series.writesPerOperation * Self.operations)
        #expect(persistence.batchWrites == writes.batch)
        #expect(await queue.unacknowledgedSeqs.count == sealed)
        #expect(await queue.pendingPointCount == (series == .pending ? Self.operations : 0))
        return sample
    }

    private func median(_ values: [Int]) -> Int { values.sorted()[values.count / 2] }

    /// Live bytes and blocks over every malloc zone.
    private func heap() -> (bytes: Int, blocks: Int) {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return (Int(statistics.size_in_use), Int(statistics.blocks_in_use))
    }
}

private typealias MallocLogger = @convention(c) @Sendable (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

private let countedAllocations = Atomic<Int>(0)
private let countedBytes = Atomic<Int>(0)

/// Called by libmalloc on every allocation and release, so it must not allocate. The type bits are those of
/// libmalloc's `stack_logging.h`: 2 allocates, 4 releases (both for a reallocation), 8 says a zone comes first.
private let countAllocation: MallocLogger = { type, first, second, third, _, _ in
    guard type & 2 != 0 else { return }
    let zoned = type & 8 != 0
    let size = type & 4 != 0 ? (zoned ? third : second) : (zoned ? second : first)
    countedAllocations.wrappingAdd(1, ordering: .relaxed)
    countedBytes.wrappingAdd(Int(bitPattern: size), ordering: .relaxed)
}

/// libmalloc's `malloc_logger` hook, which the system's allocation tools use. It is exported but in no public header,
/// so it is looked up at run time and first checked against known allocations. Nil when it cannot be trusted: absent,
/// already taken (malloc stack logging) or not counting.
private struct AllocationCounter {
    private let slot: UnsafeMutablePointer<MallocLogger?>

    init?() {
        #if os(macOS)
        // RTLD_DEFAULT
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else { return nil }
        slot = symbol.assumingMemoryBound(to: MallocLogger?.self)
        guard slot.pointee == nil else { return nil }

        var blocks = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
        start()
        for index in blocks.indices { blocks[index] = malloc(12_345) }
        stop()
        let seen = totals
        for block in blocks { free(block) }
        // Other threads may add to the totals, never take away.
        guard seen.allocations >= blocks.count, seen.bytes >= blocks.count * 12_345 else { return nil }
        #else
        return nil
        #endif
    }

    func start() {
        countedAllocations.store(0, ordering: .relaxed)
        countedBytes.store(0, ordering: .relaxed)
        slot.pointee = countAllocation
    }

    func stop() { slot.pointee = nil }

    var totals: (allocations: Int, bytes: Int) {
        (countedAllocations.load(ordering: .relaxed), countedBytes.load(ordering: .relaxed))
    }
}

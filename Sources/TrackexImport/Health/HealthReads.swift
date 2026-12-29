import Foundation
import TrackexCore

/// One route as Health gave it.
struct ReadRoute: Sendable {
    var points: [HealthRoutePoint]
    /// The time zone its workout was done in, when Health has it.
    var timeZone: TimeZone?

    /// The UTC offset of the route's points: its workout's time zone, else what the phone or the Watch recorded near
    /// its start, else `present`, which `assumed` then says.
    func offset(
        recordedIn held: (any HeldRecordingReading)?, else present: @escaping @Sendable (Date) -> Int
    ) async throws -> (minutes: @Sendable (Date) -> Int, assumed: Bool) {
        if let timeZone { return ({ timeZone.secondsFromGMT(for: $0) / 60 }, false) }
        if let start = points.map(\.timestamp).filter(ImportSanity.plausible).min(),
           let recorded = try await held?.recordedOffsetMinutes(near: start) {
            return ({ _ in recorded }, false)
        }
        return (present, true)
    }
}

/// A route Health could not read, and why.
struct UnreadableRoute: Sendable {
    var id: UUID
    var error: any Error
}

extension HealthRouteImporter {
    /// Reads the routes `concurrency` at a time and hands each one on in the order of `ids`, whatever order the reads
    /// finish in. A read that fails for one route is handed on as a failure; a locked Health store ends them all.
    /// A cancel is checked before and after each route is handed on, so none is left half handled, and throws
    /// `CancellationError`; reads still outstanding are cancelled and, if they do not stop, abandoned, so the caller
    /// never waits for them.
    func readRoutes(
        _ ids: [UUID], _ handle: (UUID, Result<ReadRoute, any Error>) async throws -> Void
    ) async throws {
        let source = source
        try await withThrowingTaskGroup(of: (Int, Result<ReadRoute, any Error>).self) { group in
            var next = 0
            func startRead() {
                let index = next
                let id = ids[index]
                next += 1
                group.addTask {
                    do {
                        let route = try await abandoningOnCancel {
                            let points = try await source.points(ofRoute: id)
                            return ReadRoute(points: points, timeZone: try await source.timeZone(ofRoute: id))
                        }
                        return (index, .success(route))
                    } catch let error as CancellationError {
                        throw error
                    } catch HealthImportError.storeInaccessible {
                        throw HealthImportError.storeInaccessible
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            while next < min(concurrency, ids.count) { startRead() }
            var early: [Int: Result<ReadRoute, any Error>] = [:]
            var turn = 0
            do {
                while let (index, read) = try await group.next() {
                    early[index] = read
                    while let read = early.removeValue(forKey: turn) {
                        try Task.checkCancellation()
                        let id = ids[turn]
                        turn += 1
                        if next < ids.count { startRead() }
                        try await handle(id, read)
                        try Task.checkCancellation()
                    }
                }
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }
}

/// Runs `operation` in a task of its own and returns its result, or throws `CancellationError` as soon
/// as the caller is cancelled. The operation is cancelled too; if it ignores that (a HealthKit query
/// that cannot be stopped), it is left to finish and its result is dropped.
func abandoningOnCancel<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let once = ResumeOnce<T>()
    let inner = Task {
        do {
            once.resume(.success(try await operation()))
        } catch {
            once.resume(.failure(error))
        }
    }
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { once.attach($0) }
    } onCancel: {
        inner.cancel()
        once.resume(.failure(CancellationError()))
    }
}

/// A continuation resumed by the first of several results, whether it arrives before or after the
/// continuation is attached; later results are dropped.
final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    /// Held only until a continuation takes it, so a query that keeps its handler alive keeps no result.
    private var result: Result<T, any Error>?
    private var finished = false

    /// True once a result has arrived; later ones are dropped.
    var isFinished: Bool { lock.withLock { finished } }

    func attach(_ continuation: CheckedContinuation<T, any Error>) {
        let ready = lock.withLock { () -> Result<T, any Error>? in
            if let result {
                self.result = nil
                return result
            }
            self.continuation = continuation
            return nil
        }
        if let ready { continuation.resume(with: ready) }
    }

    func resume(_ value: Result<T, any Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<T, any Error>? in
            guard !finished else { return nil }
            finished = true
            if continuation == nil { result = value }
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: value)
    }
}

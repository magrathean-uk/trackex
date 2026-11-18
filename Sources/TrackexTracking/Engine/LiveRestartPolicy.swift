import Foundation

/// How the live location stream is started again when it ends on its own (TRK-5, RB-2). It pauses for
/// a growing time between restarts and stops after `maximumRestarts` in a row with no update in
/// between. The source then keeps its significant-change and visit monitoring and starts the live
/// stream again with a fresh policy at the next such event.
struct LiveRestartPolicy: Sendable, Equatable {
    /// The pause before the first restart, doubling to the second value.
    static let backoffSeconds: ClosedRange<Double> = 5...60
    /// Restarts in a row, without an update between, before the source waits for a relaunch event instead.
    static let maximumRestarts = 5

    private(set) var backoff = backoffSeconds.lowerBound
    private(set) var restarts = 0

    /// An update arrived: the next restart starts from the shortest pause again.
    mutating func updateArrived() {
        backoff = Self.backoffSeconds.lowerBound
        restarts = 0
    }

    /// The pause before the next restart, or nil once the restarts are used up.
    mutating func nextPause() -> Double? {
        guard restarts < Self.maximumRestarts else { return nil }
        restarts += 1
        let pause = backoff
        backoff = min(backoff * 2, Self.backoffSeconds.upperBound)
        return pause
    }
}

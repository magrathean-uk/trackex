import Foundation

/// Done of total, for `ImportRunTracker`.
public protocol ImportStepProgress: Sendable, Hashable {
    var done: Int { get }
    var total: Int { get }
}

extension HealthImportProgress: ImportStepProgress {}
extension GPXImportProgress: ImportStepProgress {}

/// The import run to show and its progress, from updates that may arrive out of order (each hops to
/// the main actor on its own task). A run is shown from its start until it finishes; a newer run
/// replaces an older one; nothing of a finished run comes back; progress never steps back within a run.
public struct ImportRunTracker<Progress: ImportStepProgress>: Sendable, Hashable {
    /// The run on screen; nil when none is running.
    public private(set) var run: Int?
    /// Its latest progress; nil until the first step (the total is not known yet).
    public private(set) var shown: Progress?
    /// How many runs have ended, whatever started them: the signal for screens that must read the
    /// new data once a run is over.
    public private(set) var finishedRuns = 0
    private var lastFinished = 0

    public init() {}

    public var isActive: Bool { run != nil }

    public mutating func start(_ number: Int) {
        show(number)
    }

    public mutating func progress(_ number: Int, _ step: Progress) {
        guard show(number) else { return }
        if let current = shown, current.done > step.done { return }
        shown = step
    }

    public mutating func finish(_ number: Int) {
        finishedRuns += 1
        lastFinished = max(lastFinished, number)
        if let run, run <= lastFinished {
            self.run = nil
            shown = nil
        }
    }

    /// Makes `number` the run on screen unless it has finished or a newer one is shown; true when it is.
    @discardableResult private mutating func show(_ number: Int) -> Bool {
        guard number > lastFinished else { return false }
        if let run {
            if number < run { return false }
            if number == run { return true }
        }
        run = number
        shown = nil
        return true
    }
}

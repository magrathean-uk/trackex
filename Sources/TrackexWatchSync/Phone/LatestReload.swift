import Foundation

/// Latest wins for a screen that reloads on every change: a reload publishes only when no later reload has
/// started, so a read suspended at an await that finishes after a newer one never overwrites the newer saved
/// state or rolls its time back.
@MainActor
public final class LatestReload {
    private var generation = 0

    public init() {}

    /// Runs `load` and hands its value to `publish` unless another reload started meanwhile.
    public func run<Value>(_ load: () async -> Value, publish: (Value) -> Void) async {
        generation += 1
        let mine = generation
        let value = await load()
        guard mine == generation else { return }
        publish(value)
    }
}

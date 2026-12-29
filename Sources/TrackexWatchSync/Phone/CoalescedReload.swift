import Foundation

/// One read at a time for a value on screen that many events ask for again. A request made before a read has
/// begun joins it. One made during a read starts a single further read when that ends, and the earlier result is
/// not published: it may show the state from before the event. So every event is followed by a read that began
/// after it, results never arrive out of order, and events in a row cost no more than two reads.
///
/// The read does not belong to the task that asked for it, so leaving the screen while one waits loses nothing.
@MainActor
public final class CoalescedReload {
    private var next: (@MainActor () async -> Void)?
    private var isReading = false

    public init() {}

    /// Reads with `load` and hands the value to `publish`, unless a newer request replaces it first.
    public func request<Value>(
        _ load: @escaping @MainActor () async -> Value, publish: @escaping @MainActor (Value) -> Void
    ) {
        next = { [weak self] in
            let value = await load()
            guard let self, self.next == nil else { return }
            publish(value)
        }
        guard !isReading else { return }
        isReading = true
        Task {
            while let read = next {
                next = nil
                await read()
            }
            isReading = false
        }
    }
}

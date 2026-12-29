import Foundation
import Synchronization
import TrackexCore

/// Sends the phone's first context once. At a launch three things want it out: the receiver before it handles a batch,
/// the zone observation with its first value, and the activation of the session, before which nothing can be sent.
/// The receiver owns it (`own`). The observation waits for that (`ended`) and leaves out a context that was just tried
/// (`wasTried`). The activation sends only what this session has not been given (`isOut`), so it is the retry of a send
/// that failed, and still gives a newly paired watch the whole context.
public final class LaunchContext: Sendable {
    /// What the launch is about; the heartbeat and the settings have their own publishers.
    private struct Contents: Equatable {
        let zones: [ZoneCircle]
        let ack: WatchAck?

        init(_ context: PhoneContext) { (zones, ack) = (context.zones, context.ack) }
    }

    private struct State {
        /// Rises with every activation of the session.
        var session: UInt64 = 0
        /// The last contents given to the session, and the session they were given to; nil after a failed send.
        var given: (contents: Contents, session: UInt64)?
        var tried: Contents?
    }

    private let state = Mutex(State())
    private let launch: AsyncStream<Never>
    private let launchInput: AsyncStream<Never>.Continuation

    public init() { (launch, launchInput) = AsyncStream<Never>.makeStream() }

    /// Every context goes out through here, whoever publishes it.
    public func send(_ context: PhoneContext, by send: (PhoneContext) throws -> Void) throws {
        let contents = Contents(context)
        // Noted before the send, with the session it began in: a send that began before the activation does not count
        // for the session after it, however late its failure is known.
        state.withLock { ($0.given, $0.tried) = ((contents, $0.session), contents) }
        do {
            try send(context)
        } catch {
            state.withLock { if $0.given?.contents == contents { $0.given = nil } }
            throw error
        }
    }

    /// The session has these zones and this acknowledgement.
    public func isOut(_ context: PhoneContext) -> Bool {
        state.withLock { state in
            guard let given = state.given else { return false }
            return given.contents == Contents(context) && given.session == state.session
        }
    }

    /// The last send, whatever came of it, was of these zones and this acknowledgement.
    public func wasTried(_ context: PhoneContext) -> Bool { state.withLock { $0.tried == Contents(context) } }

    /// Returns once the owner's first context went out or failed, or its launch was given up.
    public func ended() async { for await _ in launch {} }

    /// The owner: sends the first context with the stored zones and acknowledgement, then handles the deliveries.
    public func own(
        _ receiver: PhoneWatchReceiver, publisher: PhoneContextPublisher, zones: @Sendable () async -> [ZoneCircle]?
    ) async {
        defer { launchInput.finish() }
        guard !Task.isCancelled else { return }
        // The generation goes first, so a zone edit published while the zones are read wins.
        let asOf = await publisher.zonesGeneration
        let stored = await zones()
        await receiver.run(zones: stored, zonesAsOf: asOf, unless: isOut, launched: { self.launchInput.finish() })
    }

    /// Call at once when the session has been activated, then `resend` when the zones are settled. `heldSent`: the last
    /// context, sent too early, was held by the link and has just gone out.
    public func activated(heldSent: Bool = false) {
        state.withLock { state in
            state.session += 1
            if heldSent { state.given?.session = state.session }
        }
    }

    /// After an activation: the whole context, unless this session has it.
    public func resend(
        _ receiver: PhoneWatchReceiver, publisher: PhoneContextPublisher, zones: @Sendable () async -> [ZoneCircle]?
    ) async {
        let asOf = await publisher.zonesGeneration
        let stored = await zones()
        _ = try? await receiver.launch(zones: stored, zonesAsOf: asOf, unless: isOut)
    }
}

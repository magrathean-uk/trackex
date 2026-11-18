import TrackexCore

/// The sessions and monitors one recording holds, each kept alive by its ending until `invalidate`.
/// On iOS these are the Always `CLServiceSession` and the significant-change and visit monitoring
/// (`CoreLocationSampleSource.beginSessions`). Platform-neutral so its lifecycle is tested on the host.
@MainActor
final class HeldLocationSessions: LocationSessionHandle {
    private var endings: [@MainActor () -> Void]

    /// Holds the endings in order; each runs once, in that order, on the first `invalidate`.
    init(_ endings: [@MainActor () -> Void]) {
        self.endings = endings
    }

    var isHeld: Bool { !endings.isEmpty }

    func invalidate() {
        let pending = endings
        endings = []
        for end in pending { end() }
    }
}

import Foundation

/// An excluded zone as G edits it; zones live on G's devices only.
public struct Zone: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    public var circle: ZoneCircle

    public init(id: UUID, name: String, circle: ZoneCircle) {
        self.id = id
        self.name = name
        self.circle = circle
    }
}

/// The phone store's zone table, read by `PointSink` and the watch context publisher.
public protocol ZoneStoring: Sendable {
    func zones() async throws -> [Zone]
    /// Inserts or replaces by `id`; the radius must lie in `Contract.circleRadiusRange`. Throws, and changes
    /// nothing, when it would add a zone beyond the most the store keeps; this is decided as the zone is written,
    /// so concurrent saves cannot pass it together.
    func save(_ zone: Zone) async throws
    func remove(id: UUID) async throws
    /// Emits the current zones, then every change.
    func updates() -> AsyncStream<[Zone]>
}

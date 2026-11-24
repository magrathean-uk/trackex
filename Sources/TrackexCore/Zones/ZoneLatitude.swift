import Foundation

extension ZoneCircle {
    /// Furthest latitude from the equator, in degrees, a zone circle may reach. The map's Web Mercator
    /// projection ends at about 85.05 degrees, and its clip of a zone out of the drawn routes only holds
    /// inside it, so a zone must stay short of that edge (DEC 24 Nov 2026 01:00 GMT).
    public static let maxZoneLatitude = 85.0

    /// True when the whole circle, measured on the contract's sphere with the renderer's clip margin,
    /// stays within `maxZoneLatitude` of the equator; the phone refuses a zone that does not.
    public var staysWithinMapLatitudes: Bool {
        guard centre.latitude.isFinite, radiusMetres.isFinite else { return false }
        let metresPerDegree = Contract.earthRadiusMetres * .pi / 180
        let reach = abs(centre.latitude) + radiusMetres * Self.clipMargin / metresPerDegree
        return reach <= Self.maxZoneLatitude
    }

    /// The renderer's enlargement of a clip circle (`MapPointProjection.clipSafety`).
    static let clipMargin = 1.0025
}

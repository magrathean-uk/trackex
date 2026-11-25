import Foundation

extension ZoneCircle {
    /// Furthest latitude from the equator, in degrees, a zone's centre may lie. The map's Web Mercator
    /// projection ends at about 85.05 degrees and its clip of a zone out of the drawn routes only holds well
    /// inside it; with the largest radius (5 km) a circle centred here stays below 84.05 degrees
    /// (DEC 24 Nov 2026 01:45 GMT).
    public static let maxZoneCentreLatitude = 84.0

    /// True when the centre lies within `maxZoneCentreLatitude` of the equator. The phone refuses to save
    /// a zone that does not, and keeps one restored from a backup inactive.
    public var staysWithinMapLatitudes: Bool {
        centre.latitude.isFinite && abs(centre.latitude) <= Self.maxZoneCentreLatitude
    }
}

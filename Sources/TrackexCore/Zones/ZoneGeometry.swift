import Foundation

/// The one plane every zone rule measures in (docs/api/hub-v1.md, geometry definitions): equirectangular around an
/// origin, with longitude taken the short way round, so a zone that spans the antimeridian holds the fixes on both
/// sides of it (#90). A raw edge runs the short way too: its far end is placed within half a world of its near
/// end, so an edge across the antimeridian stays as short as it was walked instead of spanning the world.
///
/// Away from the antimeridian every value is computed exactly as the plain formula would, so rim tests that rely
/// on exact arithmetic are unchanged.
public enum ZoneGeometry {
    /// `longitude`, or the same meridian 360 degrees east or west, whichever lies within 180 degrees of `reference`.
    public static func unwrapped(_ longitude: Double, near reference: Double) -> Double {
        let d = longitude - reference
        if d > 180 { return longitude - 360 * ((d + 180) / 360).rounded(.down) }
        if d < -180 { return longitude + 360 * ((180 - d) / 360).rounded(.down) }
        return longitude
    }

    /// Metres east and north of `origin` in the plane around it.
    public static func offset(of c: Coordinate, from origin: Coordinate) -> (x: Double, y: Double) {
        x(longitude: unwrapped(c.longitude, near: origin.longitude), latitude: c.latitude, around: origin)
    }

    /// Planar metres from `origin` to `c`.
    public static func distance(from origin: Coordinate, to c: Coordinate) -> Double {
        let p = offset(of: c, from: origin)
        return hypot(p.x, p.y)
    }

    /// Both ends of the raw edge `a`-`b` in the plane around `origin`, `b` placed the short way from `a`, as
    /// `point(at:)` does, so both agree on the way round even at exactly 180 degrees. The whole edge is then
    /// shifted by 360 degrees where that brings its midpoint within 180 degrees of `origin`: an edge no longer
    /// than half the world that reaches the origin's meridian does so within 90 degrees of its midpoint, so a
    /// circle near either end is met, whichever end lies across the antimeridian.
    public static func edge(from a: Coordinate, to b: Coordinate, around origin: Coordinate)
        -> (a: (x: Double, y: Double), b: (x: Double, y: Double)) {
        let bShort = unwrapped(b.longitude, near: a.longitude)
        let middle = (a.longitude + bShort) / 2
        let shift = unwrapped(middle, near: origin.longitude) - middle
        return (x(longitude: a.longitude + shift, latitude: a.latitude, around: origin),
                x(longitude: bShort + shift, latitude: b.latitude, around: origin))
    }

    /// The coordinate at fraction `t` along the raw edge `a`-`b`, the short way, its longitude in -180...180.
    public static func point(at t: Double, from a: Coordinate, to b: Coordinate) -> Coordinate {
        let bLon = unwrapped(b.longitude, near: a.longitude)
        let lon = a.longitude + t * (bLon - a.longitude)
        return Coordinate(latitude: a.latitude + t * (b.latitude - a.latitude), longitude: unwrapped(lon, near: 0))
    }

    private static func x(longitude: Double, latitude: Double, around origin: Coordinate) -> (x: Double, y: Double) {
        let lat0 = origin.latitude * .pi / 180
        return (Contract.earthRadiusMetres * cos(lat0) * (longitude - origin.longitude) * .pi / 180,
                Contract.earthRadiusMetres * (latitude - origin.latitude) * .pi / 180)
    }
}

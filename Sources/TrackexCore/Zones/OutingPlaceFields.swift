import Foundation

/// Where a pilot outing began, as the watch's diagnostics log records it. The log can be shared, so a place
/// inside a zone is written as that zone's radius alone, with no coordinate of the place or of the zone (#213).
public enum OutingPlaceFields {
    public static func fields(phone: Coordinate?, zones: ZoneSet) -> [String: DiagnosticsValue] {
        guard let phone else { return [:] }
        let deepest = zones.circles
            .map { (circle: $0, gap: ZoneGeometry.distance(from: $0.centre, to: phone) - $0.radiusMetres) }
            .filter { $0.gap < 0 }
            .min { $0.gap < $1.gap }
        if let deepest { return ["zone_radius_m": .double(deepest.circle.radiusMetres)] }
        return ["phone_lat": .double(phone.latitude), "phone_lon": .double(phone.longitude)]
    }
}

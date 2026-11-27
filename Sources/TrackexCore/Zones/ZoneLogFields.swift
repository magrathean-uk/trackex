import Foundation

/// Position fields for the watch's diagnostics log. The log can be shared, so it never holds zone geometry or a
/// position inside a zone (round 2 review, #213): inside a zone a position is logged as its depth alone
/// (`zone_edge_m`, negative), outside as its coordinates with the distance to the nearest zone edge when there
/// are zones. The pilot report measures from these distances instead of from zone centres.
public enum ZoneLogFields {
    public static func position(_ c: Coordinate, zones: ZoneSet) -> [String: DiagnosticsValue] {
        let edge = zones.distanceToEdge(c)
        if let edge, edge < 0 { return ["zone_edge_m": .double(edge)] }
        var fields: [String: DiagnosticsValue] = ["lat": .double(c.latitude), "lon": .double(c.longitude)]
        if let edge { fields["zone_edge_m"] = .double(edge) }
        return fields
    }

    /// A zone entered or left: its radius, never its centre.
    public static func transition(_ zone: ZoneCircle) -> [String: DiagnosticsValue] {
        ["radius_m": .double(zone.radiusMetres)]
    }
}

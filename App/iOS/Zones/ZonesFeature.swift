import MapKit
import SwiftUI
import TrackexCore
import TrackexUI

enum ZonesFeature: FeatureEntry {
    @MainActor static func entry(_ environment: AppEnvironment) -> some View {
        let history = environment.history
        return ZoneEditorView(
            model: ZoneEditorModel(
                store: environment.zones, deletions: environment.deletions, keeper: .shared),
            start: ShellLauncher.shared.model?.lastFix,
            fallbackStart: { await Self.fallbackStart(history: history) })
            .modifier(ZoneRefusalNotice())
    }

    /// With no location fix: the last recorded point, then the device's region (`ZoneStart`). Both reads are best
    /// effort; a failed one only leaves the next choice.
    static func fallbackStart(history: any HistoryReading) async -> ZoneStartView? {
        let tracks = try? await history.tracks(period: .all, level: MapSimplification.coarsest).value.days
        if let tracks, let view = ZoneStart.resolve(history: tracks, deviceRegion: nil) { return view }
        return await deviceRegion()
    }

    /// The centre of the device's region, found by searching its name. Sends only the region's name to Apple's
    /// map search, as every map search does, and needs no location permission.
    private static func deviceRegion() async -> ZoneStartView? {
        guard let code = Locale.current.region?.identifier,
            let name = Locale.current.localizedString(forRegionCode: code)
        else { return nil }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = name
        request.resultTypes = .address
        guard let response = try? await MKLocalSearch(request: request).start() else { return nil }
        let region = response.boundingRegion
        let metres = region.span.latitudeDelta * 111_320
        return ZoneStart.resolve(
            history: [],
            deviceRegion: ZoneStartView(
                centre: Coordinate(latitude: region.center.latitude, longitude: region.center.longitude),
                distanceMetres: metres))
    }
}

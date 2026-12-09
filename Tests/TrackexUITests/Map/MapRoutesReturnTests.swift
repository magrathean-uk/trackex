#if os(iOS) || os(macOS)
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// A2: "Show My Routes" shows only when there is history and none of it is in view.
@MainActor
@Suite struct MapRoutesReturnTests {
    private let history = MKMapRect(x: 1_000, y: 1_000, width: 500, height: 500)

    @Test func showsWhenTheViewLeftTheHistory() {
        let away = MKMapRect(x: 10_000, y: 10_000, width: 300, height: 600)
        #expect(MapRoutesReturn.shows(visible: away, routeBounds: history, drawnInView: nil))
        #expect(MapRoutesReturn.shows(visible: away, routeBounds: history, drawnInView: false))
    }

    @Test func showsInsideTheBoxOnlyWhenWhatIsDrawnThereIsKnownEmpty() {
        let inside = MKMapRect(x: 1_100, y: 1_100, width: 50, height: 100)
        #expect(MapRoutesReturn.shows(visible: inside, routeBounds: history, drawnInView: false))
        #expect(!MapRoutesReturn.shows(visible: inside, routeBounds: history, drawnInView: true))
        // A tile still loading: wait rather than flash the control.
        #expect(!MapRoutesReturn.shows(visible: inside, routeBounds: history, drawnInView: nil))
    }

    @Test func neverWithoutHistoryOrAView() {
        let view = MKMapRect(x: 0, y: 0, width: 300, height: 600)
        #expect(!MapRoutesReturn.shows(visible: view, routeBounds: .null, drawnInView: false))
        #expect(!MapRoutesReturn.shows(visible: .null, routeBounds: history, drawnInView: false))
    }

    @Test func theModelCountsFramingRequests() async {
        let model = MapModel(history: MapStubHistory(levels: [:]), zones: nil)
        #expect(model.framingRequest == 0)
        model.showMyRoutes()
        model.showMyRoutes()
        #expect(model.framingRequest == 2)
    }
}
#endif

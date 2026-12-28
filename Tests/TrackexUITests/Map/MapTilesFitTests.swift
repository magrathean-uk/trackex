import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

extension MapTilesTests {
    /// Without a box from the hub, the first fit takes in the whole loaded history, worked out with the content.
    @Test func withoutTheHubsBoxTheFitTakesInTheLoadedHistory() async throws {
        let history = bigHistory(days: 30, vertices: 1_000)
        let (model, _) = await model(history: history, answer: .init(tilesAllowed: true, pending: []))
        #expect(model.drawsFromTiles && model.tileSummaryBounds == nil)
        let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
        defer { driver.stop() }
        var applied = false
        driver.onApplied = { applied = true }
        driver.refresh(model, wantsBounds: true)
        #expect(driver.routeBounds(model).isNull, "nothing is worked out on the main actor")
        try await requireEvent("the prepared content was applied") { applied }
        let whole = GlowOverlayContent.bounds(of: history)
        #expect(MKMapRectEqualToRect(try #require(driver.fitBounds), whole))
        #expect(MKMapRectEqualToRect(driver.routeBounds(model), whole))
    }
}

import CoreGraphics
import Testing
@testable import TrackexUI

@Suite("Zones layout")
struct ZonesLayoutTests {
    // iPhone SE (3rd generation): 667 pt tall, 20 pt status bar and a 44 pt inline bar, no home indicator.
    private let seMap: CGFloat = 667
    private let seTop: CGFloat = 64
    private var seContainer: CGFloat { seMap - seTop }

    @Test("The panel takes at most half the height under the bar, so the map keeps the rest")
    func panelCapLeavesTheMap() {
        let cap = ZonesLayout.panelCap(containerHeight: seContainer)
        #expect(ZonesLayout.panelMaxFraction == 0.5)
        #expect(cap == 301)
        #expect(seContainer - cap >= seContainer / 2)
        #expect(ZonesLayout.panelCap(containerHeight: 0) == 0)
    }

    @Test("Add zone here sits above the panel and the map's Legal link")
    func addHereAboveThePanelAndAttribution() {
        let padding = ZonesLayout.addHereBottomPadding(
            panelHeight: 120, mapHeight: seMap, top: seTop, bottom: 0, cellHeight: MagraLayout.minimumTapTarget)
        // The drawn capsule's foot is 4 pt above the cell's foot.
        let capsuleFoot = padding + TrackexLayout.compactBarInset
        #expect(capsuleFoot == 120 + TrackexLayout.mapAttributionClearance + MagraSpace.s)
    }

    @Test("Add zone here never goes behind the bar, at any panel height or cell height", arguments: [
        (CGFloat(301), CGFloat(44)), (301, 180), (301, 320), (560, 44), (120, 520)
    ])
    func addHereStaysUnderTheBar(panelHeight: CGFloat, cellHeight: CGFloat) {
        let padding = ZonesLayout.addHereBottomPadding(
            panelHeight: panelHeight, mapHeight: seMap, top: seTop, bottom: 0, cellHeight: cellHeight)
        let capsuleTop = seMap - padding - cellHeight + TrackexLayout.compactBarInset
        #expect(capsuleTop >= seTop + MagraSpace.s)
        #expect(padding >= 0)
    }
}

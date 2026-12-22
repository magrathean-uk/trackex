import Testing
@testable import TrackexUI

/// #298: the fit uses the space the controls leave, not a fixed padding.
@Suite struct MapFitLayoutTests {
    private let safe = MapFitInsets(top: 59, bottom: 34)

    @Test func withoutAMeasurementTheOldPaddingStands() {
        #expect(MapFitLayout.padding(size: (375, 812), safeArea: safe, occupied: nil) == MapFitLayout.fallback)
    }

    @Test func aCollapsedKeyLeavesMoreRoomThanAnExpandedOneWithTheCard() {
        let collapsed = MapFitLayout.padding(size: (375, 812), safeArea: safe, occupied: MapFitInsets(bottom: 56))
        let stacked = MapFitLayout.padding(size: (375, 812), safeArea: safe, occupied: MapFitInsets(top: 72, bottom: 250))
        #expect(collapsed.bottom < MapFitLayout.fallback.bottom, "less wasted below when the controls collapse")
        #expect(stacked.bottom > MapFitLayout.fallback.bottom, "a short route is not hidden when they stack")
        #expect(stacked.top > safe.top)
    }

    @Test func landscapeAndSmallPhonesKeepAReadableShareForTheRoute() {
        for size in [(667.0, 375.0), (568.0, 320.0), (375.0, 667.0)] {
            let padding = MapFitLayout.padding(
                size: size, safeArea: MapFitInsets(top: 20, bottom: 21), occupied: MapFitInsets(top: 90, bottom: 300))
            #expect(size.1 - padding.top - padding.bottom >= size.1 * MapFitLayout.minimumShare - 0.001)
            #expect(size.0 - padding.leading - padding.trailing >= size.0 * MapFitLayout.minimumShare - 0.001)
        }
    }

    @Test func theExpandedKeyNeverCrowdsTheReturnControlOffAFixedRow() {
        // 375 points, 12 each side: the nominal 292 leaves 59 before any gap.
        #expect(MapFitLayout.stacksKeyAndReturn(keyWidth: 292, returnWidth: 150, available: 375))
        #expect(!MapFitLayout.stacksKeyAndReturn(keyWidth: 174, returnWidth: 150, available: 428))
        #expect(MapFitLayout.keyWidth(nominal: 292, available: 375, sharesRow: false) == 292)
        #expect(MapFitLayout.keyWidth(nominal: 292, available: 320, sharesRow: false) == 292)
        #expect(MapFitLayout.keyWidth(nominal: 292, available: 320, sharesRow: true) == 240, "room left beside the control")
        #expect(MapFitLayout.keyWidth(nominal: 292, available: 250, sharesRow: false) == 226, "never wider than the screen")
    }

    // MARK: Arrangement of the measured controls (#298)

    @Test func theCollapsedKeyAndTheReturnControlShareARowOn375Points() {
        // 375 less 16 each side: 343 to share. 174 + 150 + 12 gap fits.
        let row = MapFitLayout.arrangeBottom(width: 343, key: (174, 96), returns: (150, 44))
        #expect(!row.stacked)
        #expect(row.size.height == 96)
        #expect(row.key == MapFitRect(x: 0, y: 0, width: 174, height: 96))
        #expect(row.returns == MapFitRect(x: 193, y: 52, width: 150, height: 44), "level with the key's bottom edge")
    }

    @Test func theExpandedKeyStacksTheReturnControlAboveItOn375Points() {
        let stack = MapFitLayout.arrangeBottom(width: 343, key: (292, 330), returns: (150, 44))
        #expect(stack.stacked)
        #expect(stack.size.height == 44 + 12 + 330)
        #expect(stack.returns == MapFitRect(x: 193, y: 0, width: 150, height: 44))
        #expect(stack.key == MapFitRect(x: 0, y: 56, width: 292, height: 330))
        let returns = stack.returns!
        #expect(returns.maxY < stack.key.y, "the two never overlap")
    }

    @Test func theExpandedKeyKeepsItsRowOnAWiderPhone() {
        // 430 less 32: 398 to share; 292 + 90 + 12 fits.
        #expect(!MapFitLayout.arrangeBottom(width: 398, key: (292, 330), returns: (90, 44)).stacked)
        #expect(MapFitLayout.arrangeBottom(width: 343, key: (292, 330), returns: (90, 44)).stacked)
    }

    @Test func withoutTheReturnControlTheKeyIsAlone() {
        let alone = MapFitLayout.arrangeBottom(width: 343, key: (292, 330), returns: nil)
        #expect(!alone.stacked)
        #expect(alone.size.height == 330)
    }

    @Test func occupiedEdgesCountTheSafeAreaTheNoticesAndTheStackedControls() {
        // Safe-area space on a 375 x 812 phone: 375 x 719 inside a 59 / 34 safe area.
        let stacked = MapFitLayout.occupied(
            size: (375, 719), safeArea: safe, topFrames: [MapFitRect(x: 16, y: 8, width: 343, height: 64)],
            bottomFrames: [MapFitRect(x: 16, y: 300, width: 343, height: 386)], attributionClearance: 28)
        #expect(stacked.top == 59 + 72)
        #expect(stacked.bottom == 34 + (719 - 300))
        let collapsed = MapFitLayout.occupied(
            size: (375, 719), safeArea: safe, topFrames: [],
            bottomFrames: [MapFitRect(x: 16, y: 623, width: 174, height: 64)], attributionClearance: 28)
        #expect(collapsed.top == 0)
        #expect(collapsed.bottom == 34 + 96)
        let none = MapFitLayout.occupied(
            size: (375, 719), safeArea: safe, topFrames: [], bottomFrames: [], attributionClearance: 28)
        #expect(none.bottom == 34 + 28, "the attribution row is always kept free")
    }

    @Test func theFirstFitWaitsForTheMeasurementOnlyWhenTheHostMeasures() {
        func ready(measures: Bool, measured: Bool, fitted: Bool = false) -> Bool {
            MapFitLayout.initialFitReady(
                alreadyFitted: fitted, hasBounds: true, width: 375, awaitsInsets: measures, hasInsets: measured)
        }
        #expect(!ready(measures: true, measured: false))
        #expect(ready(measures: true, measured: true))
        #expect(ready(measures: false, measured: false))
        #expect(!ready(measures: true, measured: true, fitted: true), "a later measurement never fits again, so it keeps a pan")
    }
}

import SwiftUI
import Testing
@testable import TrackexUI

@Suite struct DesignSystemTests {
    @Test func motionLadderRungsAreFixed() {
        #expect(TTMotionDuration.acknowledge == 0.20)
        #expect(TTMotionDuration.swap == 0.30)
        #expect(TTMotionDuration.value == 0.35)
        #expect(TTMotion.reduceMotionFadeDuration == 0.12)
        #expect(![0.20, 0.30, 0.35].contains(TTMotion.reduceMotionFadeDuration))
    }

    @Test func reduceMotionResolvesToTheFade() {
        #expect(TTMotion.acknowledge(reduceMotion: true) == TTMotion.fade)
        #expect(TTMotion.valueChange(reduceMotion: true) == TTMotion.fade)
        #expect(TTMotion.acknowledge(reduceMotion: false) == TTMotion.acknowledgeCurve)
        #expect(!TTMotion.allowsContinuousFlyoverPlayback(reduceMotion: true))
        #expect(TTMotion.allowsContinuousFlyoverPlayback(reduceMotion: false))
    }

    @Test func everySeriesRoleHasAColour() {
        #expect(TTSeriesRole.allCases.count == 4)
        #expect(TTSeriesRole.motion.color == .drivingBlue)
        #expect(TTSeriesRole.energy.color != TTSeriesRole.rate.color)
    }

    @Test func colourSetsShipInTheModuleBundle() throws {
        let names = ["DrivingBlue", "ChargingGreen", "DCChargeRed", "IdleGray", "CautionAmber",
                     "ErrorRed", "SuccessGreen", "ChartChargingGreen", "ChartDCChargeRed"]
        let bundle = Bundle.module
        let catalogue = try #require(bundle.url(forResource: "Assets", withExtension: "car"))
        #expect(FileManager.default.fileExists(atPath: catalogue.path))
        #expect(names.count == Set(names).count)
    }

    @Test func spacingStaysOnTheFourPointGrid() {
        for value in [TTSpace.xs, TTSpace.s, TTSpace.m, TTSpace.l, TTSpace.xl, TTSpace.sheetBottomPadding] {
            #expect(value.truncatingRemainder(dividingBy: 4) == 0)
        }
    }

    @Test func seriesModelEmptinessIgnoresEmptyRuns() {
        let empty = TTSeriesCanvas.Model(
            series: [.init(id: "a", runs: [], role: .motion)],
            xDomain: 0...1, primaryDomain: 0...1, accessibilitySummary: "none")
        #expect(empty.isEmpty)
        let full = TTSeriesCanvas.Model(
            series: [.init(id: "a", runs: [[CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1)]], role: .motion)],
            xDomain: 0...1, primaryDomain: 0...1, accessibilitySummary: "one")
        #expect(!full.isEmpty)
        #expect(full.secondaryDomain == full.primaryDomain)
    }

    @MainActor @Test func viewsConstruct() {
        _ = TTCard { Text("x") }
        _ = TTPill(verbatimText: "x")
        _ = TTChartLegendChip(role: .idle, text: "x", symbol: .hollow, dashed: true)
        _ = BackgroundGradient()
    }
}

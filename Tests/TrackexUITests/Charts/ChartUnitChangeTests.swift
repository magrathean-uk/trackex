import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// #193: a change of the distance units replaces the chart and the samples a scrub reads together.
@MainActor
@Suite("Chart unit change")
struct ChartUnitChangeTests {
    private let metric = Locale(identifier: "en_IE")
    private let british = Locale(identifier: "en_GB")

    private func loaded(_ points: [Point]) async -> DayModel {
        let model = DayModel(
            day: LocalDay("2026-11-13")!, history: ChartsHistory(points: points), deletions: ChartsDeletions(script: []))
        model.unitsLocale = metric
        await model.load()
        return model
    }

    private func hours(_ seconds: Double) -> Double { seconds / 3600 }

    @Test("The old samples are released, and the new ones are the chart's")
    func oldSamplesAreReleased() async throws {
        let model = await loaded(ChartsFixture.steady)
        weak var old = model.chartReadings
        #expect(old != nil)
        model.unitsLocale = british
        #expect(old == nil, "the first units' samples are still held")
        #expect(model.chartReadings != nil)
        #expect(model.chart?.readout?(hours(52))?.hasSuffix("22 mph") == true)
    }

    @Test("A mark being read stays where it is, and the next reading matches the chart in every units")
    func scrubStateIsKept() async throws {
        let model = await loaded(ChartsFixture.steady)
        model.scrub(to: hours(52))
        let place = try #require(model.scrubPlace)
        #expect(place.coordinate == ChartsFixture.steady[5].coordinate)
        for locale in [british, metric] {
            model.unitsLocale = locale
            #expect(model.scrubPlace == place)
            model.scrub(to: hours(78))
            #expect(model.scrubPlace?.coordinate == ChartsFixture.steady[8].coordinate)
            let readout = try #require(model.chart?.readout)
            #expect(readout(hours(78)) == readout(hours(80)))
            model.scrub(to: hours(52))
        }
    }

    @Test("A gap still reads nothing after the units change")
    func gapsStayGaps() async throws {
        let first = (0...5).map { ChartsFixture.point(Double($0) * 10, east: 100 + Double($0) * 50) }
        var second = (10...15).map { ChartsFixture.point(Double($0) * 10, east: 500 + Double($0) * 50) }
        second[0].breakBefore = true
        let model = await loaded(first + second)
        model.unitsLocale = british
        #expect(model.chart?.series[0].runs.count == 2)
        for (seconds, reads) in [(40.0, true), (75, false), (110, true)] {
            model.scrub(to: hours(seconds))
            #expect((model.scrubPlace != nil) == reads)
            #expect((model.chart?.readout?(hours(seconds)) != nil) == reads)
        }
    }

    @Test("A day without a known speed has no chart and no samples, before and after")
    func absentChartStaysAbsent() async {
        let model = await loaded((0...5).map { ChartsFixture.point(Double($0) * 10, east: 100 + Double($0) * 50, speed: -1) })
        for locale in [metric, british] {
            model.unitsLocale = locale
            #expect(model.chart == nil)
            #expect(model.chartReadings == nil)
            model.scrub(to: hours(20))
            #expect(model.scrubPlace == nil)
        }
    }
}

import CoreGraphics
import Foundation
import SwiftUI

/// The legend of the speed colours on a floating surface: "Speed, km/h" (or mph), the renderer's fixed
/// scale as a 6 pt ramp, and the tick speeds as bare numbers at their ramp positions.
public struct MapSpeedLegend: View {
    public init() {}

    /// The shell's locale, whose measurement system follows the Distance units picker.
    @Environment(\.locale) private var locale

    /// The tick row, the legend's width and the labels' estimated width grow with the text size, so the
    /// numbers neither clip nor collide. The width is a maximum: the legend takes what the screen inset
    /// leaves, and drops tick labels that would still touch.
    @ScaledMetric(relativeTo: .caption2) private var tickRowHeight = TTSpace.m
    @ScaledMetric(relativeTo: .caption2) private var width = TTLayout.legendWidth
    @ScaledMetric(relativeTo: .caption2) private var characterWidth: CGFloat = 7

    /// Height of the ramp capsule.
    private static let rampHeight: CGFloat = 6

    public var body: some View {
        VStack(alignment: .leading, spacing: TTSpace.xs) {
            Text(Self.title(locale: locale))
                .foregroundStyle(Color.textSecondary)
            LinearGradient(
                stops: Self.stops.map { Gradient.Stop(color: Color(cgColor: $0.colour), location: $0.location) },
                startPoint: .leading, endPoint: .trailing)
                .frame(height: Self.rampHeight)
                .clipShape(Capsule())
            tickLabels
                .frame(height: tickRowHeight)  // fixed: the row never absorbs spare height
                .foregroundStyle(Color.textSecondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .font(TTType.stripLabel)
        .padding(.horizontal, TTSpace.m)
        .padding(.vertical, TTSpace.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(maxWidth: width)  // at most the scaled width, less where the screen inset is narrower
        .ttFloatingSurface(RoundedRectangle(cornerRadius: TTRadius.floating, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.accessibilityText(locale: locale))
        .accessibilityIdentifier("map.speedLegend")
    }

    /// Labels at their ramp positions; the end ones are pulled inside the legend and a label that would
    /// touch its neighbour is left out.
    private var tickLabels: some View {
        GeometryReader { proxy in
            let ticks = Self.tickSpeeds(locale: locale).map {
                (location: Self.tickLocation($0), text: Self.tickText($0, locale: locale))
            }
            ForEach(Self.tickPlacements(ticks, width: proxy.size.width, characterWidth: characterWidth), id: \.index) { place in
                Text(ticks[place.index].text)
                    .fixedSize()
                    .position(x: place.centre, y: proxy.size.height / 2)
            }
        }
    }

    /// The labels to draw, left to right: each centred on its ramp position, pulled inside `0...width`, and
    /// kept only when it clears the last kept label by `gap`. `characterWidth` estimates a label's width.
    nonisolated static func tickPlacements(
        _ ticks: [(location: Double, text: String)], width: CGFloat, characterWidth: CGFloat, gap: CGFloat = 4
    ) -> [(index: Int, centre: CGFloat)] {
        var placed: [(index: Int, centre: CGFloat)] = []
        var lastRight = -CGFloat.infinity
        for (index, tick) in ticks.enumerated() {
            let half = CGFloat(tick.text.count) * characterWidth / 2
            let centre = min(max(CGFloat(tick.location) * width, half), max(half, width - half))
            guard centre - half >= lastRight + gap else { continue }
            placed.append((index, centre))
            lastRight = centre + half
        }
        return placed
    }

    /// Gradient stops sampled from `TTRoute.colour(atPosition:)`, so the legend shows exactly the
    /// colours the renderer draws.
    nonisolated static var stops: [(location: Double, colour: CGColor)] {
        let count = 8
        return (0...count).map { index in
            let location = Double(index) / Double(count)
            return (location, TTRoute.colour(atPosition: location))
        }
    }

    /// The labelled speeds (m/s): 5, 20, 50 and 100 km/h, or 5, 10, 30 and 60 mph in a miles locale.
    nonisolated static func tickSpeeds(locale: Locale = .autoupdatingCurrent) -> [Double] {
        if usesMiles(locale) {
            return TTRoute.legendTicksMph.map { metresPerSecond($0, unit: .milesPerHour) }
        }
        return TTRoute.legendTicksKmh.map { metresPerSecond($0, unit: .kilometersPerHour) }
    }

    private nonisolated static func metresPerSecond(_ value: Double, unit: UnitSpeed) -> Double {
        Measurement(value: value, unit: unit).converted(to: .metersPerSecond).value
    }

    /// A tick's position along the legend, 0 to 1: its place on the ramp.
    nonisolated static func tickLocation(_ metresPerSecond: Double) -> Double {
        TTRoute.speedPosition(metresPerSecond)
    }

    private nonisolated static func usesMiles(_ locale: Locale) -> Bool {
        locale.measurementSystem == .us || locale.measurementSystem == .uk
    }

    /// The heading: "Speed, km/h", or "Speed, mph" in a miles locale.
    nonisolated static func title(locale: Locale = .autoupdatingCurrent) -> String {
        // Fixed road-sign symbols: MeasurementFormatter spells them "km/hr" or "mi/hr" in some locales.
        usesMiles(locale) ? "Speed, mph" : "Speed, km/h"
    }

    /// A tick's number in the locale's road unit, whole, without the unit.
    nonisolated static func tickText(_ metresPerSecond: Double, locale: Locale = .autoupdatingCurrent) -> String {
        let unit: UnitSpeed = usesMiles(locale) ? .milesPerHour : .kilometersPerHour
        let value = Measurement(value: metresPerSecond, unit: UnitSpeed.metersPerSecond).converted(to: unit).value
        return value.formatted(.number.precision(.fractionLength(0)).locale(locale))
    }

    /// A speed in the locale's road unit, whole numbers.
    nonisolated static func label(_ metresPerSecond: Double, locale: Locale = .autoupdatingCurrent) -> String {
        Measurement(value: metresPerSecond, unit: UnitSpeed.metersPerSecond).formatted(
            .measurement(width: .abbreviated, usage: .general, numberFormatStyle: .number.precision(.fractionLength(0)))
                .locale(locale))
    }

    /// The ramp's real ends: 0 and the top of the scale, in the locale's unit.
    nonisolated static func accessibilityText(locale: Locale = .autoupdatingCurrent) -> String {
        "Speed colours from violet at \(label(0, locale: locale)) to pale yellow at \(label(TTRoute.speedScaleTop, locale: locale))"
    }
}

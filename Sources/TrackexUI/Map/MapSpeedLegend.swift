import CoreGraphics
import Foundation
import SwiftUI

/// The legend of the speed colours on a floating surface: "Speed, km/h" (or mph), the renderer's fixed
/// scale as a 6 pt ramp, and the tick speeds as bare numbers at their ramp positions.
public struct MapSpeedLegend: View {
    public init() {}

    /// The tick row and the legend's width grow with the text size, so the numbers neither clip nor collide.
    @ScaledMetric(relativeTo: .caption2) private var tickRowHeight = TTSpace.m
    @ScaledMetric(relativeTo: .caption2) private var width = TTLayout.legendWidth

    /// Height of the ramp capsule.
    private static let rampHeight: CGFloat = 6

    public var body: some View {
        VStack(alignment: .leading, spacing: TTSpace.xs) {
            Text(Self.title())
                .foregroundStyle(Color.textSecondary)
            LinearGradient(
                stops: Self.stops.map { Gradient.Stop(color: Color(cgColor: $0.colour), location: $0.location) },
                startPoint: .leading, endPoint: .trailing)
                .frame(height: Self.rampHeight)
                .clipShape(Capsule())
            Color.clear
                .frame(minHeight: tickRowHeight)
                .overlay { tickLabels }
                .foregroundStyle(Color.textSecondary)
        }
        .font(TTType.stripLabel)
        .padding(.horizontal, TTSpace.m)
        .padding(.vertical, TTSpace.s)
        .frame(width: min(width, TTLayout.legendWidth * 1.4))
        .mapFloatingSurface(RoundedRectangle(cornerRadius: TTRadius.floating, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.accessibilityText)
        .accessibilityIdentifier("map.speedLegend")
    }

    /// Labels at their ramp positions; the end ones are pulled inside the legend.
    private var tickLabels: some View {
        GeometryReader { proxy in
            ForEach(Self.tickSpeeds(), id: \.self) { speed in
                Text(Self.tickText(speed))
                    .fixedSize()
                    .position(x: Self.labelCentre(for: speed, width: proxy.size.width), y: proxy.size.height / 2)
            }
        }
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

    private nonisolated static func labelCentre(for speed: Double, width: CGFloat) -> CGFloat {
        CGFloat(tickLocation(speed)) * width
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

    private static var accessibilityText: String {
        let speeds = tickSpeeds()
        return "Speed colours from violet at \(label(speeds[0])) to pale yellow at \(label(speeds[speeds.count - 1]))"
    }
}

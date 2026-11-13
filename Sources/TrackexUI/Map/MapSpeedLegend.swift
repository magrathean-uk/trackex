import CoreGraphics
import Foundation
import SwiftUI

/// The legend of the speed colours: the renderer's fixed scale as a gradient, with speeds below it.
public struct MapSpeedLegend: View {
    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: TTSpace.xs) {
            Text("Speed")
                .font(TTType.caption)
                .foregroundStyle(.secondary)
            LinearGradient(
                stops: Self.stops.map { Gradient.Stop(color: Color(cgColor: $0.colour), location: $0.location) },
                startPoint: .leading, endPoint: .trailing)
                .frame(height: TTSpace.s)
                .clipShape(Capsule())
            Color.clear
                .frame(height: TTSpace.l)
                .overlay { tickLabels }
                .font(TTType.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(TTSpace.m)
        .frame(maxWidth: 240)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: TTRadius.card))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.accessibilityText)
        .accessibilityIdentifier("map.speedLegend")
    }

    /// Labels at their ramp positions; the end ones are pulled inside the legend.
    private var tickLabels: some View {
        GeometryReader { proxy in
            ForEach(Self.tickSpeeds(), id: \.self) { speed in
                Text(Self.label(speed))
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

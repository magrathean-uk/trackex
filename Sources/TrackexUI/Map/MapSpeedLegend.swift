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
            HStack {
                ForEach(Self.labelSpeeds, id: \.self) { speed in
                    Text(Self.label(speed))
                    if speed != Self.labelSpeeds.last { Spacer(minLength: TTSpace.s) }
                }
            }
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

    /// Gradient stops sampled from `GlowRenderCore.speedColour` across `GlowRenderCore.speedScale`,
    /// so the legend shows exactly the colours the renderer draws.
    nonisolated static var stops: [(location: Double, colour: CGColor)] {
        let scale = GlowRenderCore.speedScale
        let count = 8
        return (0...count).map { index in
            let location = Double(index) / Double(count)
            let speed = scale.lowerBound + location * (scale.upperBound - scale.lowerBound)
            return (location, GlowRenderCore.speedColour(speed))
        }
    }

    /// Speeds (m/s) labelled under the gradient: both ends of the scale and its middle.
    nonisolated static var labelSpeeds: [Double] {
        let scale = GlowRenderCore.speedScale
        return [scale.lowerBound, (scale.lowerBound + scale.upperBound) / 2, scale.upperBound]
    }

    /// A speed in the locale's road unit, whole numbers.
    nonisolated static func label(_ metresPerSecond: Double, locale: Locale = .autoupdatingCurrent) -> String {
        Measurement(value: metresPerSecond, unit: UnitSpeed.metersPerSecond).formatted(
            .measurement(width: .abbreviated, usage: .general, numberFormatStyle: .number.precision(.fractionLength(0)))
                .locale(locale))
    }

    private static var accessibilityText: String {
        let speeds = labelSpeeds
        return "Speed colours from blue at \(label(speeds[0])) to red at \(label(speeds[speeds.count - 1]))"
    }
}

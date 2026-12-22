import SwiftUI

extension TrackexSeriesCanvas {
    /// One x label ready to draw: its text, the x it hangs from and how it hangs there.
    struct PlacedLabel {
        let text: GraphicsContext.ResolvedText
        let x: CGFloat
        let anchor: UnitPoint

        /// The horizontal extent the label covers.
        var span: ClosedRange<CGFloat> {
            let width = text.measure(in: CGSize(width: CGFloat.infinity, height: .infinity)).width
            let start = x - width * anchor.x
            return start...(start + width)
        }
    }

    /// The labels under the plot. The first and last hang inside the plot's edges, so the first never meets
    /// the y label '0' at the corner and the last is not cut off by the canvas. At large text sizes the clock
    /// labels are wider than their spacing: those that would collide are left out.
    func drawXLabels(context: inout GraphicsContext, plot: CGRect) {
        let placed = model.xLabels.map { item in
            let anchor: UnitPoint =
                item.position <= model.xDomain.lowerBound ? .topLeading
                : item.position >= model.xDomain.upperBound ? .topTrailing : .top
            return PlacedLabel(text: context.resolve(label(item.text)), x: x(for: item.position, plot: plot), anchor: anchor)
        }
        for index in Self.keptLabels(placed.map(\.span), gap: Self.xLabelGap) {
            let item = placed[index]
            context.draw(item.text, at: CGPoint(x: item.x, y: plot.maxY + 4), anchor: item.anchor)
        }
    }

    /// The least room between two x labels.
    static let xLabelGap: CGFloat = 8

    /// Which x labels to draw, given each one's horizontal extent in order: the first always, the last when it
    /// clears the first, and each one between when it clears the label kept before it and the last.
    nonisolated static func keptLabels(_ spans: [ClosedRange<CGFloat>], gap: CGFloat) -> [Int] {
        guard let first = spans.indices.first else { return [] }
        func clear(_ left: ClosedRange<CGFloat>, _ right: ClosedRange<CGFloat>) -> Bool {
            left.upperBound + gap <= right.lowerBound
        }
        let last = spans.indices.last.flatMap { $0 != first && clear(spans[first], spans[$0]) ? $0 : nil }
        var kept = [first]
        for index in spans.indices.dropFirst().dropLast() {
            guard let previous = kept.last, clear(spans[previous], spans[index]) else { continue }
            if let last, !clear(spans[index], spans[last]) { continue }
            kept.append(index)
        }
        if let last { kept.append(last) }
        return kept
    }
}

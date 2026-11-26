import Foundation

/// How Day details arranges its four readings (docs/design/DESIGN.md, "Day details"): 2 x 2, or one
/// column when a label or value needs the width.
public enum DayFigureLayout {
    /// The figures split into rows of `columns`; the last row may be short.
    public static func rows<Figure>(_ figures: [Figure], columns: Int) -> [[Figure]] {
        let width = max(1, columns)
        return stride(from: 0, to: figures.count, by: width).map { Array(figures[$0..<min($0 + width, figures.count)]) }
    }
}

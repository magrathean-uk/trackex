import Foundation

/// How the day strip arranges its figures: one row of three while collapsed, a 2x2 grid of four when
/// expanded (docs/design/DESIGN.md, "Day view"). The grid keeps each figure wide enough to stay on one
/// or two lines at the largest Dynamic Type size, where one row of four cannot.
public enum DayFigureLayout {
    /// Columns per row: 2 when expanded, 3 when collapsed.
    public static func columns(expanded: Bool) -> Int { expanded ? 2 : 3 }

    /// The figures split into rows of `columns(expanded:)`; the last row may be short.
    public static func rows<Figure>(_ figures: [Figure], expanded: Bool) -> [[Figure]] {
        let width = columns(expanded: expanded)
        return stride(from: 0, to: figures.count, by: width).map { Array(figures[$0..<min($0 + width, figures.count)]) }
    }
}

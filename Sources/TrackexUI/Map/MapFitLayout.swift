import Foundation

/// Edge insets in points, apart from UIKit so the arrangement can be tested on the host.
public struct MapFitInsets: Equatable, Sendable {
    public var top: Double
    public var leading: Double
    public var bottom: Double
    public var trailing: Double

    public init(top: Double = 0, leading: Double = 0, bottom: Double = 0, trailing: Double = 0) {
        self.top = top
        self.leading = leading
        self.bottom = bottom
        self.trailing = trailing
    }

    public static let zero = MapFitInsets()
}

/// How much of the map a fit may use once the controls over it are counted (#298). The fixed padding that stood
/// in for them wasted space when the key was collapsed and hid a short route when it, the pairing card and the
/// return control stacked; this takes the edges the view measured, the safe area and the attribution, and keeps a
/// readable share of the map free whatever they add up to.
public enum MapFitLayout {
    /// What a fit reserved before the controls were measured (`GlowMapView`): above, below and per side.
    public static let fallback = MapFitInsets(top: 120, leading: 32, bottom: 160, trailing: 32)
    /// Air between a control and the fitted route.
    public static let margin = 16.0
    /// The least share of the height and of the width a fit leaves for the route.
    public static let minimumShare = 0.4

    /// The padding for a fit in a map of `size`: per edge the larger of the safe area and the measured `occupied`
    /// edge (controls, notices, attribution), plus `margin`; then, when the edges leave less than `minimumShare` of
    /// the height or width, every edge on that axis scaled down together. Without a measurement, `fallback`.
    public static func padding(
        size: (width: Double, height: Double), safeArea: MapFitInsets, occupied: MapFitInsets?
    ) -> MapFitInsets {
        guard let occupied else { return fallback }
        func edge(_ safe: Double, _ covered: Double) -> Double { max(safe, covered) + margin }
        var result = MapFitInsets(
            top: edge(safeArea.top, occupied.top), leading: edge(safeArea.leading, occupied.leading),
            bottom: edge(safeArea.bottom, occupied.bottom), trailing: edge(safeArea.trailing, occupied.trailing))
        let height = max(size.height, 1), width = max(size.width, 1)
        let vertical = result.top + result.bottom
        if vertical > height * (1 - minimumShare) {
            let scale = height * (1 - minimumShare) / vertical
            result.top *= scale
            result.bottom *= scale
        }
        let horizontal = result.leading + result.trailing
        if horizontal > width * (1 - minimumShare) {
            let scale = width * (1 - minimumShare) / horizontal
            result.leading *= scale
            result.trailing *= scale
        }
        return result
    }

    /// The width the expanded speed key can take: its nominal width, or what a row leaves after the side margins
    /// and the return control's minimum when both share the bottom edge, so the two never overlap on a narrow
    /// phone (375 points leave 59 after a 292-point key and two 12-point margins).
    public static func keyWidth(
        nominal: Double, available: Double, sideMargin: Double = 12, sharesRow: Bool, siblingMinimum: Double = 44
    ) -> Double {
        let room = available - 2 * sideMargin
        guard sharesRow else { return min(nominal, max(room, 0)) }
        return min(nominal, max(room - siblingMinimum - sideMargin, 0))
    }

    /// Whether the key and the return control must stack: side by side they would not both fit.
    public static func stacksKeyAndReturn(
        keyWidth: Double, returnWidth: Double, available: Double, sideMargin: Double = 12
    ) -> Bool {
        keyWidth + returnWidth + 3 * sideMargin > available
    }
}

/// A rectangle in points, apart from CoreGraphics so the arrangement can be tested on the host.
public struct MapFitRect: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
}

/// Where the bottom controls sit and how much room they take (#298).
public struct MapBottomArrangement: Equatable, Sendable {
    public var size: (width: Double, height: Double)
    public var key: MapFitRect
    public var returns: MapFitRect?
    /// The return control sits above the key because the two would collide on one row.
    public var stacked: Bool

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.size == rhs.size && lhs.key == rhs.key && lhs.returns == rhs.returns && lhs.stacked == rhs.stacked
    }
}

extension MapFitLayout {
    /// The speed key at the leading edge and the return control at the trailing edge of one row, or the return
    /// control above the key when `key.width + returns.width + gap` would not fit in `width` (a 292-point key and
    /// the control on a 375-point phone). `key` is the key's size when offered `width`, so it is already no wider
    /// than the screen allows.
    public static func arrangeBottom(
        width: Double, key: (width: Double, height: Double), returns: (width: Double, height: Double)?,
        gap: Double = 12
    ) -> MapBottomArrangement {
        guard let returns else {
            return MapBottomArrangement(
                size: (width, key.height), key: MapFitRect(x: 0, y: 0, width: key.width, height: key.height),
                returns: nil, stacked: false)
        }
        let returnX = max(width - returns.width, 0)
        if key.width + returns.width + gap > width {
            let height = returns.height + gap + key.height
            return MapBottomArrangement(
                size: (width, height),
                key: MapFitRect(x: 0, y: returns.height + gap, width: key.width, height: key.height),
                returns: MapFitRect(x: returnX, y: 0, width: returns.width, height: returns.height), stacked: true)
        }
        let height = max(key.height, returns.height)
        return MapBottomArrangement(
            size: (width, height),
            key: MapFitRect(x: 0, y: height - key.height, width: key.width, height: key.height),
            returns: MapFitRect(x: returnX, y: height - returns.height, width: returns.width, height: returns.height),
            stacked: false)
    }

    /// What the controls cover at the top and bottom edge of the whole map, from frames measured in the safe
    /// area's own space (`size`, origin at its top leading corner): the notices there, and the bottom controls
    /// (the speed key, the return control and the Pair card above them). The bottom never falls under the attribution row.
    public static func occupied(
        size: (width: Double, height: Double), safeArea: MapFitInsets, topFrames: [MapFitRect],
        bottomFrames: [MapFitRect], attributionClearance: Double
    ) -> MapFitInsets {
        let top = topFrames.map(\.maxY).max().map { safeArea.top + max($0, 0) } ?? 0
        let measuredBottom = bottomFrames.map { safeArea.bottom + max(size.height - $0.y, 0) }.max() ?? 0
        return MapFitInsets(top: top, bottom: max(measuredBottom, safeArea.bottom + attributionClearance))
    }

    /// Whether the first fit may run: the routes and a size are known and, when the host measures its controls, so
    /// are they (a fit before that would use the fixed padding and be wrong the moment the key is measured).
    public static func initialFitReady(
        alreadyFitted: Bool, hasBounds: Bool, width: Double, awaitsInsets: Bool, hasInsets: Bool
    ) -> Bool {
        !alreadyFitted && hasBounds && width > 0 && (!awaitsInsets || hasInsets)
    }
}

import CoreGraphics
import Foundation

/// Everything the Day camera's automatic fit depends on (#304): the visible route's bounds, the map's size, the
/// edges the chrome and notices occupy and the settled sheet height. A change in any of them is a reason to fit
/// again; the sheet's height alone was not enough, because a changed route, a rotation or a notice can arrive at
/// the same height.
public struct DayFitKey: Equatable, Sendable {
    public struct Bounds: Equatable, Sendable {
        public var x: Double, y: Double, width: Double, height: Double

        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    public struct Edges: Equatable, Sendable {
        public var top: CGFloat, left: CGFloat, bottom: CGFloat, right: CGFloat

        public init(top: CGFloat, left: CGFloat, bottom: CGFloat, right: CGFloat) {
            self.top = top
            self.left = left
            self.bottom = bottom
            self.right = right
        }

        public static let zero = Edges(top: 0, left: 0, bottom: 0, right: 0)
    }

    /// Map-point bounds of the route that is drawn; nil when nothing is.
    public var bounds: Bounds?
    public var viewport: CGSize
    public var insets: Edges
    /// Day details' settled height from the bottom edge; nil while it is closed.
    public var sheetHeight: CGFloat?

    public init(bounds: Bounds?, viewport: CGSize, insets: Edges, sheetHeight: CGFloat?) {
        self.bounds = bounds
        self.viewport = viewport
        self.insets = insets
        self.sheetHeight = sheetHeight
    }

    /// The smallest map height worth fitting the route into above the sheet.
    public static let minimumRouteRoom: CGFloat = 120

    public static func hasRouteRoom(viewportHeight: CGFloat, topInset: CGFloat, bottomInset: CGFloat) -> Bool {
        viewportHeight - topInset - bottomInset >= minimumRouteRoom
    }

    public var canFit: Bool { bounds != nil && viewport.width > 0 && viewport.height > 0 }

    /// The same frame with the sheet closed, to tell whether what a saved camera framed still holds.
    public var withoutSheet: DayFitKey {
        var key = self
        key.sheetHeight = nil
        return key
    }
}

/// Decides when the Day camera fits, keeps the camera to return to while the sheet is open and leaves a camera the
/// owner moved alone (#304). Pure: the map view acts on what `update` returns and reports pans through
/// `userMovedCamera`.
public struct DayCameraPlan: Sendable {
    public struct Step: Equatable, Sendable {
        /// Keep the current camera to return to when the sheet closes.
        public var saveCamera = false
        /// Fit the route, within the key's insets.
        public var fit = false
        /// Put the saved camera back.
        public var restoreCamera = false

        public init(saveCamera: Bool = false, fit: Bool = false, restoreCamera: Bool = false) {
            self.saveCamera = saveCamera
            self.fit = fit
            self.restoreCamera = restoreCamera
        }
    }

    private var last: DayFitKey?
    /// The owner moved the camera since the route last changed: no automatic fit overrides it.
    private var moved = false
    /// The frame (sheet closed) the saved camera was taken in; nil when none is kept.
    private var savedFrame: DayFitKey?
    /// The owner moved the camera since it was saved, so closing the sheet keeps it where it is.
    private var movedSinceSave = false

    public init() {}

    /// The owner panned, zoomed or rotated the map.
    public mutating func userMovedCamera() {
        moved = true
        movedSinceSave = true
    }

    public mutating func update(_ key: DayFitKey) -> Step {
        defer { last = key }
        guard key.canFit else { return Step() }
        if last?.bounds != key.bounds {
            // A different route is a new subject: an earlier pan does not apply to it, and a camera saved for the
            // old one would frame the wrong place.
            moved = false
            movedSinceSave = false
            savedFrame = nil
            return Step(fit: true)
        }
        guard key != last else { return Step() }
        switch (last?.sheetHeight != nil, key.sheetHeight != nil) {
        case (false, true):
            movedSinceSave = false
            savedFrame = key.withoutSheet
            return Step(saveCamera: true, fit: !moved)
        case (true, false):
            defer { savedFrame = nil }
            if movedSinceSave { return Step() }
            if savedFrame == key { return Step(restoreCamera: true) }
            return Step(fit: !moved)
        default:
            return Step(fit: !moved)
        }
    }
}

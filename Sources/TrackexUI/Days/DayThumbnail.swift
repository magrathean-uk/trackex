#if os(iOS) || os(macOS)
import SwiftUI
import TrackexCore

/// A Days row's route thumbnail: the day's simplified track with zones and deleted areas clipped out, segment
/// breaks kept, fitted with an 8 pt inset and drawn in its speed colours on `mapBackdrop`, with no tiles,
/// labels or rings. Without geometry it stays a dark tile, and the tile says why (#302): a small progress
/// indicator while the routes are read, a slashed pin for a day with no line to draw, a slashed eye when a zone or
/// deleted area hides all of the route, and the same eye as a badge on a route that is partly hidden. A tile whose
/// route or zones could not be read stays blank. Decorative: the row reads the day's words. The clipping is done
/// once per change, off the main thread (`ThumbnailFragment.build`), not in the view.
public struct DayThumbnail: View {
    let fragments: [ThumbnailFragment]
    let state: DayThumbnailState

    /// Already clipped fragments; empty draws a dark tile with no line.
    public init(fragments: [ThumbnailFragment]) {
        self.fragments = fragments
        state = fragments.isEmpty ? .noLine : .drawn
    }

    /// Clips `track` here. Nil `clipCircles` (a clip source could not be read) leaves the tile blank.
    public init(track: DayTrack?, clipCircles: [ZoneCircle]?) {
        let pieces = clipCircles.map { ThumbnailFragment.fragments(track, clipCircles: $0) } ?? []
        fragments = pieces
        state = clipCircles == nil ? .unavailable : (pieces.isEmpty ? .noLine : .drawn)
    }

    /// A day's prepared content, or nil while its geometry is still to come (`geometryPending` says whether it is) or
    /// when it could not be read (`geometryUnavailable`).
    public init(content: DayThumbnailContent?, geometryPending: Bool, geometryUnavailable: Bool = false) {
        fragments = content?.fragments ?? []
        state = DayThumbnailState.resolve(
            content: content, geometryPending: geometryPending, geometryUnavailable: geometryUnavailable)
    }

    public var body: some View {
        Canvas { context, size in
            let inset = MagraSpace.s
            let all = fragments.flatMap(\.points)
            guard let projection = ThumbnailProjection(all, size: size, inset: inset) else { return }
            for fragment in fragments {
                var path = Path()
                for (index, point) in fragment.points.enumerated() {
                    let position = projection.point(point)
                    if index == 0 { path.move(to: position) } else { path.addLine(to: position) }
                }
                context.stroke(
                    path, with: .color(Color(cgColor: fragment.colour)),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }
        .frame(width: TrackexLayout.dayThumbnail, height: TrackexLayout.dayThumbnail)
        .overlay { stateMark }
        .background(Color.mapBackdrop, in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
        .accessibilityHidden(true)
    }
}

extension DayThumbnail {
    /// What the tile shows besides the route, if anything; never a path.
    @ViewBuilder fileprivate var stateMark: some View {
        switch state {
        case .loading:
            ProgressView().controlSize(.mini).environment(\.colorScheme, .dark)
        case .noLine:
            Image(systemName: "mappin.slash").font(TrackexType.caption).foregroundStyle(TrackexInk.text2)
        case .hidden:
            Image(systemName: "eye.slash").font(TrackexType.caption).foregroundStyle(TrackexInk.text2)
        case .clipped:
            Image(systemName: "eye.slash").font(TrackexType.footnote).imageScale(.small).foregroundStyle(TrackexInk.text2)
                .padding(MagraSpace.xs)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        case .drawn, .unavailable:
            EmptyView()
        }
    }
}

/// One visible piece of a line, with its mean speed (amber when the speed is unknown).
public struct ThumbnailFragment: Sendable, Hashable {
    public let points: [Coordinate]
    let meanSpeed: Double?

    var colour: CGColor { TrackexRoute.speedColour(meanSpeed) }

    static func fragments(_ track: DayTrack?, clipCircles: [ZoneCircle]) -> [ThumbnailFragment] {
        guard let track else { return [] }
        return clippedFragments(track, clipCircles: clipCircles).fragments
    }

    /// The visible fragments of `track`, and whether any circle took part of a line away (#302). Each point is
    /// unwrapped next to the one before it, through every fragment of the day, so a crossing of the antimeridian is
    /// drawn the short way and never across the tile (round 2 review).
    static func clippedFragments(_ track: DayTrack, clipCircles: [ZoneCircle]) -> (fragments: [ThumbnailFragment], clipped: Bool) {
        var previous: Double?
        var clipped = false
        let fragments = track.lines.flatMap { line -> [ThumbnailFragment] in
            let pieces = CircleClip.outside(line.coordinates, circles: clipCircles)
            if line.coordinates.count >= 2, pieces != [line.coordinates] { clipped = true }
            // A piece of one point has nothing to stroke: it is not a drawable segment.
            return pieces.filter { $0.count >= 2 }.map { piece in
                let points = piece.map { c -> Coordinate in
                    let lon = previous.map { ZoneGeometry.unwrapped(c.longitude, near: $0) } ?? c.longitude
                    previous = lon
                    return Coordinate(latitude: c.latitude, longitude: lon)
                }
                return ThumbnailFragment(points: points, meanSpeed: line.meanSpeed)
            }
        }
        return (fragments, clipped)
    }

    /// As `build(_:clipCircles:)`, with every deleted area that applies to tracks read at `fetchedAt` (or a day's
    /// own time in `dayFetchedAt`) cut out of the days that can hold points recorded before it (`PurgedArea.clip`),
    /// so tracks read before a purge never show its interior, even after the area's zone is removed.
    public static func build(
        _ tracks: [LocalDay: DayTrack], fetchedAt: Date, dayFetchedAt: [LocalDay: Date] = [:], clipCircles: [ZoneCircle],
        purgedAreas: [PurgedArea]
    ) -> [LocalDay: [ThumbnailFragment]] {
        let clipped = PurgedArea.clip(Array(tracks.values), fetchedAt: fetchedAt, dayFetchedAt: dayFetchedAt, areas: purgedAreas)
        return build(Dictionary(clipped.map { ($0.date, $0) }, uniquingKeysWith: { _, last in last }), clipCircles: clipCircles)
    }

    /// Every day's clipped fragments, for building off the main thread; days with nothing visible are left out.
    public static func build(_ tracks: [LocalDay: DayTrack], clipCircles: [ZoneCircle]) -> [LocalDay: [ThumbnailFragment]] {
        var result: [LocalDay: [ThumbnailFragment]] = [:]
        for (date, track) in tracks {
            let pieces = fragments(track, clipCircles: clipCircles)
            if !pieces.isEmpty { result[date] = pieces }
        }
        return result
    }
}

/// Fits coordinates into a square with an inset, keeping their aspect (equirectangular, scaled by latitude).
struct ThumbnailProjection {
    let minX: Double, maxY: Double, scale: Double, offsetX: Double, offsetY: Double, xFactor: Double

    init?(_ points: [Coordinate], size: CGSize, inset: CGFloat) {
        guard let first = points.first else { return nil }
        let meanLatitude = points.reduce(0) { $0 + $1.latitude } / Double(points.count)
        xFactor = cos(meanLatitude * .pi / 180)
        var minX = first.longitude * xFactor, maxX = minX, minY = first.latitude, maxY = minY
        for point in points {
            let x = point.longitude * xFactor
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, point.latitude); maxY = max(maxY, point.latitude)
        }
        let width = max(maxX - minX, 1e-9), height = max(maxY - minY, 1e-9)
        let available = Double(min(size.width, size.height) - inset * 2)
        guard available > 0 else { return nil }
        scale = available / max(width, height)
        self.minX = minX
        self.maxY = maxY
        offsetX = Double(inset) + (available - width * scale) / 2 + Double(size.width - min(size.width, size.height)) / 2
        offsetY = Double(inset) + (available - height * scale) / 2 + Double(size.height - min(size.width, size.height)) / 2
    }

    func point(_ coordinate: Coordinate) -> CGPoint {
        CGPoint(
            x: offsetX + (coordinate.longitude * xFactor - minX) * scale,
            y: offsetY + (maxY - coordinate.latitude) * scale)
    }
}
#endif

import SwiftUI
import TrackexUI

/// Which control a measured frame belongs to (#298).
enum MapControl: Hashable {
    case notices, bottomControls
}

/// What the map's controls measured: their frames in the map's safe-area space and that space's size and safe area.
struct MapMeasure: Equatable {
    var frames: [MapControl: CGRect] = [:]
    var size = CGSize.zero
    var safeArea = EdgeInsets()
}

struct MapMeasureKey: PreferenceKey {
    static let defaultValue = MapMeasure()

    static func reduce(value: inout MapMeasure, nextValue: () -> MapMeasure) {
        let next = nextValue()
        value.frames.merge(next.frames) { $1 }
        if next.size != .zero { value.size = next.size }
        if next.safeArea != EdgeInsets() { value.safeArea = next.safeArea }
    }
}

extension View {
    /// Reports this view's frame in `space` as `control`.
    func measuredAs(_ control: MapControl, in space: NamedCoordinateSpace) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: MapMeasureKey.self, value: MapMeasure(frames: [control: proxy.frame(in: space)]))
            }
        }
    }

    /// Reports the size and safe area of the space this view fills.
    func measuringSpace() -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: MapMeasureKey.self, value: MapMeasure(size: proxy.size, safeArea: proxy.safeAreaInsets))
            }
        }
    }
}

extension MapMeasure {
    /// The edges the controls cover, or nil until the space and the first control were measured.
    var occupied: MapFitInsets? {
        guard size.width > 0, size.height > 0 else { return nil }
        func rect(_ frame: CGRect) -> MapFitRect {
            MapFitRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height)
        }
        return MapFitLayout.occupied(
            size: (size.width, size.height),
            safeArea: MapFitInsets(
                top: safeArea.top, leading: safeArea.leading, bottom: safeArea.bottom, trailing: safeArea.trailing),
            topFrames: frames[.notices].flatMap { $0.height > 0 ? [rect($0)] : nil } ?? [],
            bottomFrames: frames[.bottomControls].map { [rect($0)] } ?? [],
            attributionClearance: Double(TrackexLayout.mapAttributionClearance))
    }
}

/// The speed key and the "Show My Routes" capsule as one measured arrangement: the key at the leading edge and the
/// capsule at the trailing edge of one row, or the capsule above the key when the two would collide (the expanded
/// key on a 375-point phone). The first subview is the key, the optional second the capsule.
struct MapBottomControlsLayout: Layout {
    private func arrangement(width: CGFloat, subviews: Subviews) -> MapBottomArrangement? {
        guard let key = subviews.first else { return nil }
        let keySize = key.sizeThatFits(ProposedViewSize(width: width, height: nil))
        let capsule = subviews.count > 1 ? subviews[1].sizeThatFits(.unspecified) : nil
        return MapFitLayout.arrangeBottom(
            width: Double(width), key: (Double(keySize.width), Double(keySize.height)),
            returns: capsule.map { (Double($0.width), Double($0.height)) })
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 292
        guard let result = arrangement(width: width, subviews: subviews) else { return .zero }
        return CGSize(width: width, height: result.size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let result = arrangement(width: bounds.width, subviews: subviews) else { return }
        func place(_ view: LayoutSubview, _ frame: MapFitRect) {
            view.place(
                at: CGPoint(x: bounds.minX + frame.x, y: bounds.minY + frame.y), anchor: .topLeading,
                proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
        place(subviews[0], result.key)
        if subviews.count > 1, let frame = result.returns { place(subviews[1], frame) }
    }
}

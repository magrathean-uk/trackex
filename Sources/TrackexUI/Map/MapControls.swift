#if os(iOS) || os(macOS)
import SwiftUI
import TrackexCore

/// The floating chrome over the map: the period pill at the top centre with the time strip that drops
/// from it, the loading line and offline note under them, and the speed button at the bottom right,
/// above the menu button the map screen places in the corner.
///
/// The map screen insets this view by `TTSpace.screenPadding` at the sides; the chrome sits
/// `TTLayout.mapEdgeInset` from the safe area, so the sides are widened back by the difference.
public struct MapControls<Below: View, Leading: View>: View {
    @Bindable var model: MapModel
    private let below: Below
    private let leading: Leading
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `below` shows under the pill, the time strip and the offline note, so it keeps its place while the
    /// strip opens (the stop banner).
    ///
    /// `leading` (the status dot) shares the pill's row: it sits at the leading edge, an invisible copy
    /// balances it at the trailing edge, and the pill takes the width between, so a long title wraps
    /// instead of running under the dot.
    public init(model: MapModel, @ViewBuilder leading: () -> Leading, @ViewBuilder below: () -> Below) {
        self.model = model
        self.leading = leading()
        self.below = below()
    }

    public var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: TTSpace.s) {
                HStack(spacing: TTSpace.s) {
                    leading
                    MapPeriodPill(model: model).frame(maxWidth: .infinity)
                    leading.hidden()  // balances the leading view so the pill stays centred
                }
                .frame(minHeight: TTLayout.floatingButton)
                if model.isStripOpen {
                    MapTimeStrip(model: model)
                        .transition(stripTransition)
                } else if model.isFetching || model.phase == .loading {
                    MapLoadingLine()
                }
                if model.isStale {
                    let cause = model.staleCause ?? .unreachable
                    Label(cause.mapCaption, systemImage: cause.symbolName)
                        .font(TTType.caption)
                        .foregroundStyle(Color.textSecondary)
                        .padding(.horizontal, TTSpace.m)
                        .padding(.vertical, TTSpace.xs)
                        .mapFloatingSurface(Capsule())
                        .accessibilityIdentifier("map.stale")
                }
                below
            }
            .animation(TTMotion.animation(TTMotion.swapCurve, reduceMotion: reduceMotion), value: model.isStripOpen)

            MapSpeedButton(isOn: $model.colourBySpeed)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.bottom, TTLayout.mapEdgeInset + TTLayout.floatingButton + TTSpace.s)
        }
        .padding(.horizontal, TTLayout.mapEdgeInset - TTSpace.screenPadding)
    }

    private var stripTransition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity)
    }
}

public extension MapControls where Leading == EmptyView {
    init(model: MapModel, @ViewBuilder below: () -> Below) {
        self.init(model: model, leading: { EmptyView() }, below: below)
    }
}

public extension MapControls where Below == EmptyView, Leading == EmptyView {
    init(model: MapModel) {
        self.init(model: model, leading: { EmptyView() }, below: { EmptyView() })
    }
}

/// The 2 pt indeterminate accent line under the pill while history loads. Under Reduce Motion it is a
/// still, partly filled line.
struct MapLoadingLine: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let width: CGFloat = 120
    private static let height: CGFloat = 2
    private static let segment: Double = 0.4
    private static let period: Double = 1.2

    var body: some View {
        Group {
            if reduceMotion {
                Capsule().fill(Color.trackexAccent.opacity(TTOpacity.reducedMotionFill))
            } else {
                TimelineView(.animation) { context in
                    let phase = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: Self.period) / Self.period
                    Capsule()
                        .fill(Color.trackexAccent)
                        .frame(width: Self.width * Self.segment)
                        .offset(x: Self.width * (phase * (1 + Self.segment) - Self.segment))
                        .frame(width: Self.width, alignment: .leading)
                        .clipped()
                }
            }
        }
        .frame(width: Self.width, height: Self.height)
        .background(Color.trackexAccent.opacity(TTOpacity.medium), in: Capsule())
        .accessibilityLabel("Loading history")
        .accessibilityIdentifier("map.loading")
    }
}
#endif

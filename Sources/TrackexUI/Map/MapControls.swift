#if os(iOS) || os(macOS)
import SwiftUI
import TrackexCore

/// The top chrome over the map, as one vertical stack (docs/design/DESIGN.md, "Time strip"): the
/// `map.bar` with the Status cell the map screen supplies, the loading line under the period, the stop row
/// (`below`) 4 pt under the bar, then the time strip 8 pt under that. The stop row keeps its place while the
/// strip opens. When the stack is taller than the screen leaves it, it scrolls within that height.
///
/// The map screen places this view `TTLayout.mapEdgeInset` from the safe area at the sides.
public struct MapControls<Status: View, Below: View>: View {
    @Bindable var model: MapModel
    private let status: Status
    private let below: Below
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: MapModel, @ViewBuilder status: () -> Status, @ViewBuilder below: () -> Below) {
        self.model = model
        self.status = status()
        self.below = below()
    }

    public var body: some View {
        ViewThatFits(in: .vertical) {
            stack
            ScrollView { stack }
                .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var stack: some View {
        VStack(alignment: .leading, spacing: TTSpace.xs) {
            MapBar(model: model, status: status)
            if !model.isStripOpen, model.isFetching || model.phase == .loading {
                MapLoadingLine()
                    .padding(.leading, TTSpace.m)
            }
            below
            if model.isStripOpen {
                MapTimeStrip(model: model)
                    .padding(.top, TTSpace.xs)  // 8 pt in all under the bar or the stop row
                    .transition(stripTransition)
            }
        }
        .animation(TTMotion.animation(TTMotion.swapCurve, reduceMotion: reduceMotion), value: model.isStripOpen)
    }

    private var stripTransition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity)
    }
}

public extension MapControls where Below == EmptyView, Status == EmptyView {
    init(model: MapModel) {
        self.init(model: model, status: { EmptyView() }, below: { EmptyView() })
    }
}

/// The 2 pt indeterminate accent line under the period while history loads. Under Reduce Motion it is a
/// still, partly filled line; VoiceOver reads "Loading history" either way.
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

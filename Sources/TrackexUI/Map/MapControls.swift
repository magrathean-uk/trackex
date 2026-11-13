#if os(iOS) || os(macOS)
import SwiftUI
import TrackexCore

/// The controls over the map: period picker with previous and next, day count, offline note and
/// the speed switch with its legend.
public struct MapControls: View {
    @Bindable var model: MapModel

    public init(model: MapModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: TTSpace.s) {
            Picker("Period", selection: periodBinding) {
                ForEach(MapPeriod.allCases) { period in
                    Text(period.title).tag(period)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("map.period")

            HStack(spacing: TTSpace.s) {
                if model.filter.period != .allTime {
                    Button { model.step(-1) } label: { Image(systemName: "chevron.left") }
                        .disabled(!model.canStepBack)
                        .accessibilityLabel("Previous \(model.filter.period.title.lowercased())")
                        .accessibilityIdentifier("map.previous")
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(model.filter.title)
                        .font(TTType.cardTitle)
                    Text(dayCountText)
                        .font(TTType.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("map.dayCount")
                }
                if model.filter.period != .allTime {
                    Button { model.step(1) } label: { Image(systemName: "chevron.right") }
                        .disabled(!model.canStepForward)
                        .accessibilityLabel("Next \(model.filter.period.title.lowercased())")
                        .accessibilityIdentifier("map.next")
                }
                Spacer(minLength: TTSpace.s)
                Toggle("Speed", isOn: $model.colourBySpeed)
                    .fixedSize()
                    .font(TTType.label)
                    .accessibilityIdentifier("map.speed")
            }

            if model.isStale {
                Label("Offline: showing cached history", systemImage: "wifi.slash")
                    .font(TTType.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("map.stale")
            }
        }
        .padding(TTSpace.m)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: TTRadius.card))
    }

    private var periodBinding: Binding<MapPeriod> {
        Binding(get: { model.filter.period }, set: { model.selectPeriod($0) })
    }

    private var dayCountText: String {
        let count = model.visibleDays.count
        return count == 1 ? "1 day" : "\(count) days"
    }
}
#endif

import MapKit
import SwiftUI
import TrackexCore
import TrackexUI

struct ZoneEditorView: View {
    @State private var model: ZoneEditorModel
    @State private var position: MapCameraPosition = .automatic

    init(model: ZoneEditorModel) {
        _model = State(initialValue: model)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                mapView
                    .frame(minHeight: 280)
                panel
            }
            .navigationTitle("Zones")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task {
            model.start()
        }
        .onDisappear { model.stop() }
        .alert("Remove points inside this zone?", isPresented: offerBinding, presenting: model.offer) { _ in
            Button("Remove", role: .destructive) { model.acceptPurge() }
            Button("Keep", role: .cancel) { model.declinePurge() }
        } message: { offer in
            Text(offer.summary)
        }
    }

    private var offerBinding: Binding<Bool> {
        Binding(
            get: { model.offer?.outcome == .offered },
            set: { _ in }
        )
    }

    private var mapView: some View {
        MapReader { proxy in
            Map(position: $position) {
                ForEach(model.zones) { zone in
                    if zone.id != model.draft?.id { circle(zone, emphasised: false) }
                }
                if let draft = model.draft { circle(draft, emphasised: true) }
            }
            .gesture(
                LongPressGesture(minimumDuration: 0.5)
                    .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .local))
                    .onEnded { value in
                        guard case let .second(true, drag?) = value,
                              let point = proxy.convert(drag.location, from: .local) else { return }
                        model.beginNew(at: Coordinate(latitude: point.latitude, longitude: point.longitude))
                    }
            )
        }
    }

    @MapContentBuilder
    private func circle(_ zone: Zone, emphasised: Bool) -> some MapContent {
        let centre = CLLocationCoordinate2D(latitude: zone.circle.centre.latitude, longitude: zone.circle.centre.longitude)
        MapCircle(center: centre, radius: zone.circle.radiusMetres)
            .foregroundStyle(Color.trackexAccent.opacity(emphasised ? 0.35 : 0.2))
            .stroke(Color.trackexAccent, lineWidth: emphasised ? 3 : 1.5)
    }

    @ViewBuilder
    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let message = model.errorMessage {
                Text(message).foregroundStyle(Color.statusError)
            }
            if let offer = model.offer, offer.outcome != .offered {
                HStack {
                    Text(offer.summary)
                    Spacer()
                    Button("Done") { model.declinePurge() }
                }
            }
            if model.draft != nil {
                editor
            } else {
                list
            }
        }
        .padding()
        .frame(maxHeight: 320)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Name", text: Binding(
                get: { model.draft?.name ?? "" },
                set: { model.draft?.name = $0 }
            ))
            .textFieldStyle(.roundedBorder)
            Text("Radius \(Int(model.draft?.circle.radiusMetres ?? 0)) m")
            Slider(
                value: Binding(
                    get: { model.draft?.circle.radiusMetres ?? ZoneEditorModel.defaultRadiusMetres },
                    set: { model.setRadius($0) }
                ),
                in: ZoneEditorModel.radiusRange,
                step: 10
            )
            .accessibilityIdentifier("zoneRadiusSlider")
            HStack {
                Button("Cancel", role: .cancel) { model.cancelDraft() }
                Spacer()
                if let id = model.draft?.id, let zone = model.zones.first(where: { $0.id == id }) {
                    Button("Delete", role: .destructive) { Task { await model.delete(zone) } }
                    Spacer()
                }
                Button("Save") { Task { await model.saveDraft() } }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var list: some View {
        Group {
            if model.zones.isEmpty {
                Text("Long press the map to add a zone.").foregroundStyle(.secondary)
            } else {
                List {
                    ForEach(model.zones) { zone in
                        Button {
                            model.beginEdit(zone)
                        } label: {
                            HStack {
                                Text(zone.name)
                                Spacer()
                                Text("\(Int(zone.circle.radiusMetres)) m").foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) { Task { await model.delete(zone) } }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }
}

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
        // The map runs up behind the navigation bar to the top of the screen, as in zones.html, and
        // ends a fixed distance below the bar; the panel takes the rest. On a short screen or with the
        // keyboard up the map gives way first so the editor stays whole.
        GeometryReader { geometry in
            VStack(spacing: 0) {
                mapView
                    .frame(height: geometry.safeAreaInsets.top + mapHeight(available: geometry.size.height))
                    .overlay(alignment: .top) { barScrim(height: geometry.safeAreaInsets.top) }
                    .overlay(alignment: .bottom) { hintChip }
                panel
            }
            .ignoresSafeArea(edges: .top)
        }
        .background(Color.surfaceRaised.ignoresSafeArea())
        .navigationTitle(model.draft == nil ? "Zones" : "Zone")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .preferredColorScheme(.dark)
        .tint(Color.trackexAccent)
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

    @ViewBuilder
    private var hintChip: some View {
        if model.draft == nil {
            HStack(spacing: 6) {
                Image(systemName: "plus").foregroundStyle(Color.trackexAccent)
                Text("Long-press to add a zone").foregroundStyle(Color.textPrimary)
            }
            .font(TTType.bannerBody)
            .padding(.horizontal, TTSpace.m)
            .frame(height: 32)
            .background(Color.surfaceRaised.opacity(0.92), in: Capsule())
            .padding(.bottom, TTSpace.m)
            .allowsHitTesting(false)
            .accessibilityIdentifier("zoneHintChip")
        }
    }

    /// Keeps the title legible over the map (zones.html `.znav`: surfaceBase at 85 % fading out).
    private func barScrim(height: CGFloat) -> some View {
        LinearGradient(
            colors: [Color.surfaceBase.opacity(Self.scrimOpacity), Color.surfaceBase.opacity(0)],
            startPoint: .top, endPoint: .bottom)
            .frame(height: height)
            .allowsHitTesting(false)
    }

    private static let scrimOpacity = 0.85

    /// Room the panel keeps for the draft editor before the map shrinks.
    private static let panelMinimumHeight: CGFloat = 240

    private func mapHeight(available: CGFloat) -> CGFloat {
        min(TTLayout.zonesMapHeight, max(0, available - Self.panelMinimumHeight))
    }

    /// The farthest the camera may pull back. Further out MapKit swaps the muted street map for
    /// coloured land cover and city pins (M08 review), and a zone (radius at most 5 km) still
    /// fits well inside this.
    private static let maximumCameraDistance: Double = 60000

    private var offerBinding: Binding<Bool> {
        Binding(
            get: { model.offer?.outcome == .offered },
            set: { _ in }
        )
    }

    private var mapView: some View {
        MapReader { proxy in
            Map(position: $position, bounds: MapCameraBounds(maximumDistance: Self.maximumCameraDistance)) {
                ForEach(model.zones) { zone in
                    if zone.id != model.draft?.id { circle(zone, emphasised: false) }
                }
                if let draft = model.draft { circle(draft, emphasised: true) }
            }
            // The main map's configuration (GlowMapView.applyMapDefaults): flat, muted, no points of
            // interest, no traffic, dark.
            .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll, showsTraffic: false))
            .environment(\.colorScheme, .dark)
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
            .foregroundStyle(Color.trackexAccent.opacity(emphasised ? TTOpacity.medium : TTOpacity.light))
            .stroke(Color.trackexAccent, lineWidth: emphasised ? TTLayout.zoneStrokeSelected : TTLayout.zoneStroke)
    }

    @ViewBuilder
    private var panel: some View {
        VStack(alignment: .leading, spacing: TTSpace.m) {
            if let message = model.errorMessage {
                Text(message).font(TTType.bannerBody).foregroundStyle(Color.statusError)
            }
            if let offer = model.offer, offer.outcome != .offered {
                resultLine(offer)
            }
            if model.draft != nil {
                editor
            } else {
                list
            }
        }
        .padding(.horizontal, TTSpace.screenPadding)
        .padding(.top, TTSpace.m)
        .padding(.bottom, TTSpace.s)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.surfaceRaised)
        .overlay(alignment: .top) { Rectangle().fill(Color.hairline).frame(height: 0.5) }
    }

    private func resultLine(_ offer: PurgeOffer) -> some View {
        let colour: Color = switch offer.outcome {
        case .confirmed: .statusOK
        case .failed, .quarantined: .statusError
        default: .statusPending
        }
        return HStack(alignment: .top, spacing: 10) {
            Circle().fill(colour).frame(width: 8, height: 8).padding(.top, 6)
            Text(offer.summary).font(TTType.label).foregroundStyle(Color.textPrimary)
            Spacer()
            Button("Done") { model.declinePurge() }
                .font(TTType.bodyText)
        }
        .padding(.horizontal, TTSpace.m)
        .padding(.vertical, 10)
        .background(Color.surfaceControl, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
        .accessibilityIdentifier("zonePurgeResult")
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: TTSpace.s) {
            TextField("Name", text: Binding(
                get: { model.draft?.name ?? "" },
                set: { model.draft?.name = $0 }
            ))
            .font(TTType.rowTitle)
            .padding(.horizontal, TTSpace.m)
            .frame(height: TTLayout.minimumTapTarget)
            .background(Color.surfaceControl, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
            Text("Radius \(Int(model.draft?.circle.radiusMetres ?? 0)) m")
                .font(TTType.label)
                .foregroundStyle(Color.textPrimary)
            Slider(
                value: Binding(
                    get: { model.draft?.circle.radiusMetres ?? ZoneEditorModel.defaultRadiusMetres },
                    set: { model.setRadius($0) }
                ),
                in: ZoneEditorModel.radiusRange,
                step: 10
            )
            .tint(Color.trackexAccent)
            .accessibilityIdentifier("zoneRadiusSlider")
            HStack {
                Text("\(Int(ZoneEditorModel.radiusRange.lowerBound)) m")
                Spacer()
                Text(rangeUpperLabel)
            }
            .font(TTType.caption)
            .foregroundStyle(Color.textTertiary)
            HStack {
                Button("Cancel", role: .cancel) { model.cancelDraft() }
                    .font(TTType.rowTitle)
                Spacer()
                if let id = model.draft?.id, let zone = model.zones.first(where: { $0.id == id }) {
                    Button("Delete", role: .destructive) { Task { await model.delete(zone) } }
                        .font(TTType.rowTitle)
                        .foregroundStyle(Color.statusError)
                    Spacer()
                }
                Button("Save") { Task { await model.saveDraft() } }
                    .font(TTType.bodyEmphasized)
                    .foregroundStyle(Color.onFill)
                    .padding(.horizontal, TTSpace.xl)
                    .frame(height: TTLayout.pillHeight)
                    .background(Color.trackexAccent, in: Capsule())
            }
        }
    }

    private var rangeUpperLabel: String {
        let upper = ZoneEditorModel.radiusRange.upperBound
        return upper >= 1000 ? "\(Int(upper / 1000)) km" : "\(Int(upper)) m"
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: TTSpace.s) {
            if model.zones.isEmpty {
                Text("Long press the map to add a zone.")
                    .font(TTType.bannerBody)
                    .foregroundStyle(Color.textSecondary)
            } else {
                Text(model.zones.count == 1 ? "1 ZONE" : "\(model.zones.count) ZONES")
                    .font(TTType.caption)
                    .foregroundStyle(Color.textSecondary)
                List {
                    ForEach(model.zones) { zone in
                        Button {
                            focus(zone)
                            model.beginEdit(zone)
                        } label: {
                            HStack(spacing: TTSpace.m) {
                                Circle()
                                    .strokeBorder(Color.trackexAccent, lineWidth: TTLayout.zoneStroke)
                                    .background(Circle().fill(Color.trackexAccent.opacity(TTOpacity.light)))
                                    .frame(width: 22, height: 22)
                                Text(zone.name).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
                                Spacer()
                                Text("\(Int(zone.circle.radiusMetres)) m")
                                    .font(TTType.caption)
                                    .foregroundStyle(Color.textSecondary)
                                Image(systemName: "chevron.right")
                                    .font(TTType.statusSymbol)
                                    .foregroundStyle(Color.textTertiary)
                            }
                        }
                        .listRowBackground(Color.surfaceRaised)
                        .listRowSeparatorTint(Color.hairline)
                        .swipeActions {
                            Button("Delete", role: .destructive) { Task { await model.delete(zone) } }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
    }

    private func focus(_ zone: Zone) {
        let centre = CLLocationCoordinate2D(latitude: zone.circle.centre.latitude, longitude: zone.circle.centre.longitude)
        withAnimation {
            position = .camera(MapCamera(centerCoordinate: centre, distance: max(zone.circle.radiusMetres * 6, 600)))
        }
    }
}

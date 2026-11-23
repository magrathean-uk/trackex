import MapKit
import SwiftUI
import TrackexCore
import TrackexUI

/// Zones (docs/design/mockups/zones.html): a full-height muted, veiled map under the compact inline bar,
/// with a content-sized panel at the foot that holds the zone list or, while a zone is open, its editor.
/// A cross marks the centre of the map left visible between the bar and the panel, and "Add zone here"
/// 8 pt above the panel puts a zone at that point. A long press still adds one where it is pressed.
struct ZoneEditorView: View {
    @State var model: ZoneEditorModel
    @State var position: MapCameraPosition
    /// The point under the cross, as last converted after the camera stopped.
    @State private var mapCentre: Coordinate?
    /// The panel's measured height from the screen's bottom edge, and the space the top bar covers.
    @State var panelHeight: CGFloat = 0
    @State private var topInset: CGFloat = 0
    @State private var bottomInset: CGFloat = 0
    @State private var mapSize: CGSize = .zero
    /// The map's last visible north-south span, in metres; recentring keeps the zoom.
    @State private var visibleMetres: Double = Self.startDistance
    @State var rowHeights: [UUID: CGFloat] = [:]
    /// The coordinate the last `centre(on:metres:)` should bring under the cross.
    @State private var pendingCentre: Coordinate?
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    let start: Coordinate?

    /// `start` is the phone's last known position; the map opens there, about 1 km across, and without it
    /// follows the user's location.
    init(model: ZoneEditorModel, start: Coordinate? = nil) {
        _model = State(initialValue: model)
        _position = State(initialValue: Self.startPosition(start))
        self.start = start
    }

    /// How far above the start position the camera hangs, in metres: a street-level view.
    static let startDistance: Double = 1000

    private static func startPosition(_ fix: Coordinate?) -> MapCameraPosition {
        guard let fix else { return .userLocation(fallback: .automatic) }
        let centre = CLLocationCoordinate2D(latitude: fix.latitude, longitude: fix.longitude)
        return .camera(MapCamera(centerCoordinate: centre, distance: startDistance))
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
                MapReader { proxy in
                    mapView(proxy)
                        .overlay { centreMark }
                        .overlay(alignment: .bottom) { addHereButton(proxy) }
                }
                .ignoresSafeArea()
                panel
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelHeight = $0 }
            }
            .onAppear {
                topInset = geometry.safeAreaInsets.top
                bottomInset = geometry.safeAreaInsets.bottom
            }
            .onChange(of: geometry.safeAreaInsets) { _, insets in
                topInset = insets.top
                bottomInset = insets.bottom
            }
        }
        .navigationTitle(model.draft == nil ? "Zones" : "Zone")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(TTUI.barSurface, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .preferredColorScheme(.dark)
        .tint(Color.trackexAccent)
        .task {
            model.start()
        }
        .onDisappear { model.stop() }
        .onChange(of: panelHeight) {
            // The panel grew or shrank under an open zone: keep its ring centred in the visible map.
            if let draft = model.draft { centre(on: draft.circle.centre, metres: visibleMetres) }
        }
        .alert("Remove points inside this zone?", isPresented: offerBinding, presenting: model.offer) { _ in
            Button("Remove", role: .destructive) { model.acceptPurge() }
            Button("Keep", role: .cancel) { model.declinePurge() }
        } message: { offer in
            Text(offer.summary)
        }
        // The zone is captured when the dialog opens (`presenting`): a tap on a button also dismisses the
        // dialog, which clears `pendingDelete` before a Task started by the button would read it.
        .confirmationDialog(
            "Delete \(model.pendingDelete?.name ?? "this zone")?", isPresented: deleteBinding, titleVisibility: .visible,
            presenting: model.pendingDelete
        ) { zone in
            Button("Delete zone", role: .destructive) { Task { await model.delete(zone) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Points you chose to keep inside it will show on the map again.")
        }
    }

    private var deleteBinding: Binding<Bool> {
        Binding(
            get: { model.pendingDelete != nil },
            set: { if !$0 { model.cancelDelete() } }
        )
    }

    // MARK: The visible map

    /// The centre of the map left visible between the bar and the panel, in the map's own coordinates
    /// (the map runs under both).
    private var crossPoint: CGPoint {
        let bottom = mapSize.height - panelHeight - bottomInset
        return CGPoint(x: mapSize.width / 2, y: (topInset + max(topInset, bottom)) / 2)
    }

    /// The space left for the panel under the top bar, at most.
    var panelMaximumHeight: CGFloat {
        max(TTLayout.minimumTapTarget * 3, mapSize.height - topInset - bottomInset - TTSpace.s)
    }

    /// Moves the camera to `coordinate`, `metres` from the top to the bottom of the map. When the camera
    /// stops, `correctCentre` moves it once more if the coordinate did not land under the cross.
    func centre(on coordinate: Coordinate, metres: Double) {
        guard mapSize.height > 0 else { return }
        pendingCentre = coordinate
        let centre = CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let region = MKCoordinateRegion(
            center: centre, latitudinalMeters: metres, longitudinalMeters: metres * Double(mapSize.width / mapSize.height))
        if reduceMotion {
            position = .region(region)
        } else {
            withAnimation(TTMotion.swapCurve) { position = .region(region) }
        }
    }

    /// After a `centre(on:metres:)`: shifts the camera north or south by however far the coordinate landed
    /// from the cross, so a ring stays centred in the visible map whatever MapKit counts as the map's middle.
    private func correctCentre(_ proxy: MapProxy, region: MKCoordinateRegion) {
        guard let target = pendingCentre else { return }
        pendingCentre = nil
        let wanted = CLLocationCoordinate2D(latitude: target.latitude, longitude: target.longitude)
        guard let landed = proxy.convert(wanted, to: .local), mapSize.height > 0 else { return }
        let offset = landed.y - crossPoint.y
        guard abs(offset) > 2 else { return }
        let degreesPerPoint = region.span.latitudeDelta / Double(mapSize.height)
        let centre = CLLocationCoordinate2D(
            latitude: region.center.latitude - Double(offset) * degreesPerPoint, longitude: region.center.longitude)
        position = .region(MKCoordinateRegion(center: centre, span: region.span))
    }

    private static let metresPerDegreeLatitude = 111_320.0

    /// "Add zone here" has a real place to use: the phone's last position, or a map the owner has moved.
    /// Without either, the map shows an arbitrary default view and a zone there would be wrong.
    var canAddHere: Bool {
        Self.canAddZoneHere(start: start, centre: mapCentre, movedByOwner: position.positionedByUser)
    }

    static func canAddZoneHere(start: Coordinate?, centre: Coordinate?, movedByOwner: Bool) -> Bool {
        start != nil || (centre != nil && movedByOwner)
    }

    private func coordinate(at point: CGPoint, _ proxy: MapProxy) -> Coordinate? {
        proxy.convert(point, from: .local).map { Coordinate(latitude: $0.latitude, longitude: $0.longitude) }
    }

    /// The 36 pt "+ Add zone here" capsule in a 44 pt cell, 8 pt above the panel, while no zone is open.
    @ViewBuilder
    private func addHereButton(_ proxy: MapProxy) -> some View {
        if model.draft == nil {
            Button {
                guard canAddHere, let point = coordinate(at: crossPoint, proxy) ?? mapCentre ?? start else { return }
                model.beginNew(at: point)
            } label: {
                HStack(spacing: TTSpace.xs) {
                    if canAddHere { Image(systemName: "plus").foregroundStyle(Color.trackexAccent) }
                    Text(canAddHere ? "Add zone here" : "Move the map to the place first")
                        .foregroundStyle(canAddHere ? Color.textPrimary : Color.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(TTType.bannerTitle)
                .padding(.horizontal, TTSpace.m)
                .padding(.vertical, TTSpace.xs)
                .frame(minHeight: TTLayout.compactBarHeight)
                .ttFloatingSurface(Capsule())
                .frame(minHeight: TTLayout.minimumTapTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canAddHere)
            .padding(.horizontal, TTSpace.l)
            .padding(.bottom, panelHeight + bottomInset + TTSpace.s - TTLayout.compactBarInset)
            .accessibilityHint(canAddHere ? "Adds a zone at the cross on the map" : "Move the map to the place, then add the zone")
            .accessibilityIdentifier("zones.addHere")
        }
    }

    /// The cross at the centre of the visible map while no zone is open: where "Add zone here" puts one.
    @ViewBuilder
    private var centreMark: some View {
        if model.draft == nil, mapSize.height > 0 {
            Image(systemName: "plus")
                .font(TTType.bodyEmphasized)
                .foregroundStyle(Color.trackexAccent)
                .position(crossPoint)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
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

    private func mapView(_ proxy: MapProxy) -> some View {
        Map(position: $position, bounds: MapCameraBounds(maximumDistance: Self.maximumCameraDistance)) {
            // The veil first, so it sits under the rings and the user's position.
            MapPolygon(coordinates: MapVeilPolygon.coordinates)
                .foregroundStyle(Color.surfaceRaised.opacity(TTOpacity.mapVeil))
                .mapOverlayLevel(level: .aboveRoads)
            UserAnnotation()
            ForEach(model.zones) { zone in
                if zone.id != model.draft?.id { circle(zone, emphasised: false) }
            }
            if let draft = model.draft { circle(draft, emphasised: true) }
        }
        // The main map's configuration (GlowMapView.applyMapDefaults): flat, muted, no points of
        // interest, no traffic, dark. Attribution stays in the map above the panel.
        .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll, showsTraffic: false))
        .safeAreaPadding(.top, topInset)
        .safeAreaPadding(.bottom, panelHeight + bottomInset)
        .environment(\.colorScheme, .dark)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { mapSize = $0 }
        .onMapCameraChange(frequency: .onEnd) { context in
            correctCentre(proxy, region: context.region)
            visibleMetres = context.region.span.latitudeDelta * Self.metresPerDegreeLatitude
            mapCentre = coordinate(at: crossPoint, proxy)
                ?? Coordinate(latitude: context.region.center.latitude, longitude: context.region.center.longitude)
        }
        .gesture(
            LongPressGesture(minimumDuration: 0.5)
                .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .local))
                .onEnded { value in
                    guard case let .second(true, drag?) = value, let point = coordinate(at: drag.location, proxy) else { return }
                    model.beginNew(at: point)
                }
        )
    }

    @MapContentBuilder
    private func circle(_ zone: Zone, emphasised: Bool) -> some MapContent {
        let centre = CLLocationCoordinate2D(latitude: zone.circle.centre.latitude, longitude: zone.circle.centre.longitude)
        MapCircle(center: centre, radius: zone.circle.radiusMetres)
            .foregroundStyle(Color.trackexAccent.opacity(emphasised ? TTOpacity.medium : TTOpacity.light))
            .stroke(Color.trackexAccent, lineWidth: emphasised ? TTLayout.zoneStrokeSelected : TTLayout.zoneStroke)
    }
}

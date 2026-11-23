import MapKit
import SwiftUI
import TrackexCore
import TrackexUI

struct ZoneEditorView: View {
    @State var model: ZoneEditorModel
    @State var position: MapCameraPosition
    /// The centre of the visible map, where "Add zone here" puts a zone.
    @State private var mapCentre: Coordinate?
    private let start: Coordinate?

    /// `start` is the phone's last known position; the map opens there, about 1 km across, and without it
    /// follows the user's location.
    init(model: ZoneEditorModel, start: Coordinate? = nil) {
        _model = State(initialValue: model)
        _position = State(initialValue: Self.startPosition(start))
        self.start = start
    }

    /// How far above the start position the camera hangs, in metres: a street-level view.
    private static let startDistance: Double = 1000

    private static func startPosition(_ fix: Coordinate?) -> MapCameraPosition {
        guard let fix else { return .userLocation(fallback: .automatic) }
        let centre = CLLocationCoordinate2D(latitude: fix.latitude, longitude: fix.longitude)
        return .camera(MapCamera(centerCoordinate: centre, distance: startDistance))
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
                    .overlay { centreMark }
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

    /// "Add zone here" puts a zone at the centre of the map, marked by a small cross, so a zone does not
    /// need the long press (VoiceOver and Switch Control cannot make one).
    @ViewBuilder
    private var hintChip: some View {
        if model.draft == nil {
            Button { addZoneHere() } label: {
                HStack(spacing: 6) {
                    if canAddHere { Image(systemName: "plus").foregroundStyle(Color.trackexAccent) }
                    Text(canAddHere ? "Add zone here" : "Move the map to the place first")
                        .foregroundStyle(canAddHere ? Color.textPrimary : Color.textSecondary)
                }
                .font(TTType.bannerBody)
                .padding(.horizontal, TTSpace.m)
                .frame(minHeight: 32)
                .background(Color.surfaceRaised.opacity(0.92), in: Capsule())
                .ttMinimumTapTarget()
            }
            .buttonStyle(.plain)
            .disabled(!canAddHere)
            .padding(.bottom, TTSpace.xl + TTSpace.m)
            .accessibilityHint(canAddHere ? "Adds a zone at the centre of the map" : "Move the map to the place, then add the zone")
            .accessibilityIdentifier("zones.addHere")
        }
    }

    /// Whether "Add zone here" has a real place to use: the phone's last position, or a map the owner has
    /// moved. Without either, the map shows an arbitrary default view and a zone there would be wrong.
    var canAddHere: Bool {
        Self.canAddZoneHere(start: start, centre: mapCentre, movedByOwner: position.positionedByUser)
    }

    static func canAddZoneHere(start: Coordinate?, centre: Coordinate?, movedByOwner: Bool) -> Bool {
        start != nil || (centre != nil && movedByOwner)
    }

    private func addZoneHere() {
        guard canAddHere, let centre = mapCentre ?? start else { return }
        model.beginNew(at: centre)
    }

    /// The cross at the middle of the map while no zone is open: where "Add zone here" will put one.
    @ViewBuilder
    private var centreMark: some View {
        if model.draft == nil {
            Image(systemName: "plus")
                .font(TTType.bodyEmphasized)
                .foregroundStyle(Color.trackexAccent)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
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
                UserAnnotation()
                ForEach(model.zones) { zone in
                    if zone.id != model.draft?.id { circle(zone, emphasised: false) }
                }
                if let draft = model.draft { circle(draft, emphasised: true) }
            }
            // The main map's configuration (GlowMapView.applyMapDefaults): flat, muted, no points of
            // interest, no traffic, dark.
            .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll, showsTraffic: false))
            .environment(\.colorScheme, .dark)
            .onMapCameraChange(frequency: .onEnd) { context in
                let centre = context.region.center
                mapCentre = Coordinate(latitude: centre.latitude, longitude: centre.longitude)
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
            .foregroundStyle(Color.trackexAccent.opacity(emphasised ? TTOpacity.medium : TTOpacity.light))
            .stroke(Color.trackexAccent, lineWidth: emphasised ? TTLayout.zoneStrokeSelected : TTLayout.zoneStroke)
    }
}

import MapKit
import SwiftUI
import TrackexCore
import TrackexUI

/// Zones (docs/design/mockups/zones.html): a full-height muted, veiled map under the compact inline bar,
/// with a content-sized panel at the foot that holds the zone list or, while a zone is open, its editor.
/// The panel takes at most `ZonesLayout.panelMaxFraction` of the height at every text size; beyond that
/// its list or editor scrolls inside. A cross marks the centre of the map left visible between the bar and
/// the panel, and "Add zone here" above the panel and the map's "Legal" link puts a zone at that point; it
/// never rises under the bar. A long press still adds one where it is pressed.
struct ZoneEditorView: View {
    @State var model: ZoneEditorModel
    @State var position: MapCameraPosition
    @State private var question = PurgeQuestion()
    /// The point under the cross, as last converted after the camera stopped.
    @State private var mapCentre: Coordinate?
    /// The fallback start (last recorded point or region) has answered and moved the camera, so the map no
    /// longer shows the placeholder over 0 N 0 E.
    @State private var fallbackResolved = false
    /// The fallback start the camera was sent to; readiness waits for the camera to settle on it (APP-11).
    @State private var fallbackTarget: ZoneStartView?
    /// The panel's measured height, whole points, above the bottom safe area.
    @State var panelHeight: CGFloat = 0
    /// The screen as the container measured it. Nothing on this screen sizes the container, so neither the
    /// panel nor the camera can feed back into it.
    @State private var screen = ZonesFrame()
    /// The map's last visible north-south span, in metres; recentring keeps the zoom.
    @State private var visibleMetres: Double = Self.startDistance
    @State var rowHeights: [UUID: CGFloat] = [:]
    /// The zone list's height as laid out, to turn its scrolling off when every row shows.
    @State var listShownHeight: CGFloat = 0
    /// The open editor's content height, so the panel stays content-sized and the editor scrolls past the cap.
    @State var editorContentHeight: CGFloat = 0
    /// The "Add zone here" cell's measured height, so its position can be kept under the bar.
    @State private var addHereHeight: CGFloat = MagraLayout.minimumTapTarget
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    let start: Coordinate?
    /// Where to open without a location fix: the last recorded point, then the device's region (`ZoneStart`).
    let fallbackStart: (@Sendable () async -> ZoneStartView?)?

    /// `start` is the phone's last known position; the map opens there, about 1 km across, and without it
    /// follows the user's location. With neither, it moves to `fallbackStart` once that answers, unless the
    /// owner has already moved the map.
    init(model: ZoneEditorModel, start: Coordinate? = nil, fallbackStart: (@Sendable () async -> ZoneStartView?)? = nil) {
        _model = State(initialValue: model)
        _position = State(initialValue: Self.startPosition(start))
        self.start = start
        self.fallbackStart = fallbackStart
    }

    /// How far above the start position the camera hangs, in metres: a street-level view.
    static let startDistance: Double = 1000

    private static func startPosition(_ fix: Coordinate?) -> MapCameraPosition {
        // A fixed fallback, not `.automatic`: automatic frames the map's content, and the veil covers the world.
        guard let fix else {
            let origin = CLLocationCoordinate2D(latitude: 0, longitude: 0)
            return .userLocation(fallback: .camera(MapCamera(centerCoordinate: origin, distance: maximumCameraDistance)))
        }
        let centre = CLLocationCoordinate2D(latitude: fix.latitude, longitude: fix.longitude)
        return .camera(MapCamera(centerCoordinate: centre, distance: startDistance))
    }

    /// Without a fix, moves the camera to the owner's history or region instead of leaving it over 0 N 0 E.
    /// The camera still follows the user's location if it becomes known, and an owner who has already moved the
    /// map keeps their view.
    private func moveToFallbackStart() async {
        guard start == nil, let fallbackStart, let view = await fallbackStart() else { return }
        // Discarded once the owner has moved the map or a zone is open: a late answer must not reframe an edit.
        guard Self.acceptsLateFallback(
            draftOpen: model.draft != nil, selected: model.selection != nil, movedByOwner: position.positionedByUser)
        else { return }
        let centre = CLLocationCoordinate2D(latitude: view.centre.latitude, longitude: view.centre.longitude)
        position = .userLocation(fallback: .camera(MapCamera(centerCoordinate: centre, distance: view.distanceMetres)))
        // Ready only once the camera has settled there (onMapCameraChange): until then the cross and the centre
        // still show the old view (APP-11).
        fallbackTarget = view
    }

    static func acceptsLateFallback(draftOpen: Bool, selected: Bool, movedByOwner: Bool) -> Bool {
        !draftOpen && !selected && !movedByOwner
    }

    // Layout runs one way only (UI test run 7 hung on a loop): the container's frame sizes the panel's room,
    // the panel's content sizes the panel, and the panel's height sets the map's bottom safe area. The
    // camera callback writes nothing that sizes the map, its safe area or the panel.
    var body: some View {
        GeometryReader { _ in
            ZStack(alignment: .bottom) {
                MapReader { proxy in
                    mapView(proxy)
                        .overlay { centreMark }
                        .overlay(alignment: .bottom) { addHereButton(proxy) }
                }
                .ignoresSafeArea()
                // Sized by its content within the cap: the frame offers the panel at most the cap, and the
                // panel takes only what its rows or editor need. The frame's empty part above the panel is
                // not hit-tested, so the map keeps its gestures there.
                panel
                    .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { panelHeight = $0 }
                    .frame(maxHeight: panelCap, alignment: .bottom)
                    .padding(.top, MagraSpace.s)
            }
        }
        .onGeometryChange(for: ZonesFrame.self) { ZonesFrame($0) } action: { screen = $0 }
        .navigationTitle(model.draft == nil ? "Zones" : "Zone")
        .navigationBarTitleDisplayMode(.inline)
        // The system's glass bar floats on the always-dark map like the panel, so it is dark in both appearances
        // (B5, B7: the title failed contrast as light chrome on the night map).
        .toolbarColorScheme(.dark, for: .navigationBar)
        .task {
            model.start()
            await model.askUnanswered()
            await moveToFallbackStart()
        }
        .onDisappear { model.stop() }
        .onChange(of: model.openQuestion, initial: true) {
            if question.follow(model.openQuestion) { askOnceClosed() }
        }
        .onChange(of: panelHeight) {
            // The panel grew or shrank under an open zone: keep its ring centred in the visible map.
            if let draft = model.draft { centre(on: draft.circle.centre, metres: visibleMetres) }
        }
        // Hiding and deleting are told apart in the words: Keep hides the points, Delete Points removes them.
        // A button answers the offer it was shown with, never one that took its place meanwhile.
        .alert("Delete or keep the points inside this zone?", isPresented: offerBinding, presenting: question.shown) { offer in
            Button("Delete Points", role: .destructive) { model.acceptPurge(offer) }
            Button("Keep Points", role: .cancel) { model.declinePurge(offer) }
        } message: { offer in
            Text(offer.summary)
        }
        // The zone is captured when the dialog opens (`presenting`): a tap on a button also dismisses the
        // dialog, which clears `pendingDelete` before a Task started by the button would read it.
        .confirmationDialog(
            "Delete \(model.pendingDelete?.name ?? "this zone")?", isPresented: deleteBinding, titleVisibility: .visible,
            presenting: model.pendingDelete
        ) { zone in
            Button("Delete Zone", role: .destructive) { Task { await model.delete(zone) } }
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
    /// (the map runs under both). The map's safe area is that same band, so MapKit centres a region there.
    private var crossPoint: CGPoint {
        let panelTop = screen.top + screen.size.height - panelHeight
        return CGPoint(x: screen.mapSize.width / 2, y: (screen.top + max(screen.top, panelTop)) / 2)
    }

    /// The tallest the panel may be, at every text size.
    var panelCap: CGFloat {
        ZonesLayout.panelCap(containerHeight: screen.size.height)
    }

    /// Moves the camera to `coordinate`, `metres` from the top to the bottom of the map. The map's safe area
    /// is the band between the bar and the panel, so MapKit centres the region under the cross.
    func centre(on coordinate: Coordinate, metres: Double) {
        let mapSize = screen.mapSize
        guard mapSize.height > 0 else { return }
        let centre = CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let region = MKCoordinateRegion(
            center: centre, latitudinalMeters: metres, longitudinalMeters: metres * Double(mapSize.width / mapSize.height))
        if reduceMotion {
            position = .region(region)
        } else {
            withAnimation(TrackexMotion.swapCurve) { position = .region(region) }
        }
    }

    private static let metresPerDegreeLatitude = 111_320.0

    /// "Add zone here" has a real place to use: the phone's last position, a fallback start that has answered, or a
    /// map the owner has moved. Without any, the map shows the placeholder view and a zone there would be wrong.
    var canAddHere: Bool {
        Self.canAddZoneHere(
            start: start, centre: mapCentre, movedByOwner: position.positionedByUser, fallbackResolved: fallbackResolved)
    }

    static func canAddZoneHere(
        start: Coordinate?, centre: Coordinate?, movedByOwner: Bool, fallbackResolved: Bool = false
    ) -> Bool {
        start != nil || fallbackResolved || (centre != nil && movedByOwner)
    }

    /// Where the button opens a draft: nil until the map has a place (APP-11).
    static func addZoneHereTarget(
        start: Coordinate?, underCross: Coordinate?, centre: Coordinate?, movedByOwner: Bool, fallbackResolved: Bool
    ) -> Coordinate? {
        guard canAddZoneHere(start: start, centre: centre, movedByOwner: movedByOwner, fallbackResolved: fallbackResolved)
        else { return nil }
        return underCross ?? centre ?? start
    }

    private func coordinate(at point: CGPoint, _ proxy: MapProxy) -> Coordinate? {
        proxy.convert(point, from: .local).map { Coordinate(latitude: $0.latitude, longitude: $0.longitude) }
    }

    /// The "+ Add zone here" glass button, 8 pt above the panel and the map's attribution,
    /// while no zone is open; its position is clamped so it never goes behind the bar. It stays enabled and
    /// discoverable, but does nothing until the map has a place (`canAddHere`).
    /// While the map has no place yet (no fix and not moved), a caption above it says to move the map first.
    @ViewBuilder
    private func addHereButton(_ proxy: MapProxy) -> some View {
        if model.draft == nil {
            VStack(spacing: MagraSpace.xs) {
                if !canAddHere {
                    Text("Move the map to the place first")
                        .font(TrackexType.caption)
                        .foregroundStyle(MagraColor.text)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        // The height cap: the caption stops growing at the first accessibility size (B2).
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .padding(.horizontal, MagraSpace.m)
                        .padding(.vertical, MagraSpace.xs)
                        .trackexFloatingSurface(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
                        .accessibilityIdentifier("zones.addHere.caption")
                }
                Button {
                    guard let point = Self.addZoneHereTarget(
                        start: start, underCross: coordinate(at: crossPoint, proxy), centre: mapCentre,
                        movedByOwner: position.positionedByUser, fallbackResolved: fallbackResolved)
                    else { return }
                    model.beginNew(at: point)
                } label: {
                    Label("Add Zone Here", systemImage: "plus")
                        .font(MagraType.bodyEmphasized)
                        .foregroundStyle(MagraColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .trackexFloatingAction()
                // Off, not merely inert, until the map has a place: the caption above says what to do.
                .disabled(!canAddHere)
                .accessibilityHint(canAddHere ? "Adds a zone at the cross on the map" : "Move the map to the place first")
                .accessibilityIdentifier("zones.addHere")
            }
            .environment(\.colorScheme, .dark)
            .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { addHereHeight = $0 }
            .padding(.horizontal, MagraSpace.l)
            .padding(.bottom, ZonesLayout.addHereBottomPadding(
                panelHeight: panelHeight, mapHeight: screen.mapSize.height, top: screen.top, bottom: screen.bottom,
                cellHeight: addHereHeight))
        }
    }

    /// The cross at the centre of the visible map while no zone is open: where "Add zone here" puts one.
    @ViewBuilder
    private var centreMark: some View {
        if model.draft == nil, screen.size.height > 0 {
            Image(systemName: "plus")
                .font(MagraType.bodyEmphasized)
                .foregroundStyle(Color.trackexAccent)
                .position(crossPoint)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// The farthest the camera may pull back. Further out MapKit swaps the muted street map for
    /// coloured land cover and city pins (M08 review), and a zone (radius at most 5 km) still
    /// fits well inside this.
    static let maximumCameraDistance: Double = 60000

    private func mapView(_ proxy: MapProxy) -> some View {
        Map(position: $position, bounds: MapCameraBounds(maximumDistance: Self.maximumCameraDistance)) {
            // The veil first, so it sits under the rings and the user's position.
            MapPolygon(coordinates: MapVeilPolygon.coordinates)
                .foregroundStyle(MagraColor.card.opacity(TrackexOpacity.mapVeil))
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
        .safeAreaPadding(.top, screen.top)
        .safeAreaPadding(.bottom, panelHeight + screen.bottom)
        .environment(\.colorScheme, .dark)
        .onMapCameraChange(frequency: .onEnd) { context in
            // Only values nothing lays out from, and only when they changed: a stop that MapKit repeats
            // (a safe-area change re-frames the camera) settles instead of invalidating the screen again.
            let metres = context.region.span.latitudeDelta * Self.metresPerDegreeLatitude
            if abs(metres - visibleMetres) > visibleMetres * 0.01 { visibleMetres = metres }
            let centre = coordinate(at: crossPoint, proxy)
                ?? Coordinate(latitude: context.region.center.latitude, longitude: context.region.center.longitude)
            if centre != mapCentre { mapCentre = centre }
            let camera = context.camera.centerCoordinate
            let settled = Coordinate(latitude: camera.latitude, longitude: camera.longitude)
            // MapKit may settle on a real fix instead while the shell's start is still unknown (APP-11).
            let fix = CLLocationManager().location.map {
                Coordinate(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude)
            }
            if let target = fallbackTarget, ZoneStart.isReady(
                stopAt: settled, distanceMetres: context.camera.distance, target: target, userLocation: fix) {
                fallbackTarget = nil
                fallbackResolved = true
            }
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
            .foregroundStyle(Color.trackexAccent.opacity(emphasised ? MagraOpacity.medium : TrackexOpacity.light))
            .stroke(Color.trackexAccent, lineWidth: emphasised ? TrackexLayout.zoneStrokeSelected : TrackexLayout.zoneStroke)
    }
}

extension ZoneEditorView {
    // MARK: The purge question

    private var offerBinding: Binding<Bool> {
        Binding(
            get: { question.shown != nil },
            set: { shown in
                guard !shown else { return }
                question.closed()
                // Asked again while a question is still open: this one was replaced, or another zone's waits.
                askOnceClosed()
            }
        )
    }

    /// The system does not put up an alert while the last one is still leaving the screen.
    private func askOnceClosed() {
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            question.ask(model.openQuestion)
        }
    }
}

/// The Zones container's size inside the safe area and its insets. The map runs under the bar and the
/// home indicator, so its size adds them back.
struct ZonesFrame: Equatable {
    var size: CGSize = .zero
    var top: CGFloat = 0
    var bottom: CGFloat = 0
    var leading: CGFloat = 0
    var trailing: CGFloat = 0

    init() {}

    init(_ proxy: GeometryProxy) {
        size = proxy.size
        top = proxy.safeAreaInsets.top
        bottom = proxy.safeAreaInsets.bottom
        leading = proxy.safeAreaInsets.leading
        trailing = proxy.safeAreaInsets.trailing
    }

    var mapSize: CGSize { CGSize(width: size.width + leading + trailing, height: size.height + top + bottom) }
}

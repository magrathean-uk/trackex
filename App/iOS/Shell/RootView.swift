import SwiftUI
import TrackexUI

/// The app root: onboarding until it was finished, then always the map as the root of one
/// `NavigationStack`, with no tab bar. The map bar's trailing cell opens the Status sheet; Status's Zones
/// and Import rows close it and push onto the map's stack. A lost pairing shows a card over the map, never
/// onboarding.
struct RootView: View {
    let model: AppModel

    var body: some View {
        switch model.router.route {
        case .loading:
            ProgressView()
        case .onboarding:
            NavigationStack { OnboardingView(model: model) }
        case .main:
            MainStack(model: model)
        }
    }
}

private struct MainStack: View {
    let model: AppModel
    @State private var path: [MapMenuItem] = []
    @State private var showStatus = false
    @State private var statusDetent: PresentationDetent = .medium
    @State private var showPairing = false
    @State private var historyFreshness: HistoryFreshness?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        NavigationStack(path: $path) {
            FeatureHost.entry(MapFeature.self, model.environment)
                .environment(\.openMapMenuItem, MapMenuAction { item in open(item) })
                .environment(\.mapShellStatus, MapShellStatus(
                    outbox: model.outboxStatus, pairingLoss: model.router.pairingLoss,
                    notificationsAllowed: model.notificationAnswer != .refused))
                .environment(\.reportHistoryFreshness, HistoryFreshnessAction { historyFreshness = $0 })
                .overlay(alignment: .bottomLeading) {
                    MapCards(model: model, pair: { showPairing = true }, addZones: { path.append(.zones) })
                }
                .navigationDestination(for: MapMenuItem.self) { item in destination(item) }
        }
        .pairingSheet(isPresented: $showPairing, model: model)
        .sheet(isPresented: $showStatus) {
            StatusSheet(
                model: model, history: historyFreshness,
                open: { item in
                    showStatus = false
                    path.append(item)
                },
                done: { showStatus = false }, detent: $statusDetent)
                .accessibilityIdentifier("sync.sheet")
                .presentationDetents([.medium, .large], selection: $statusDetent)
                .presentationDragIndicator(.visible)
                .presentationBackground(Color.surfaceBase)
        }
    }

    private func open(_ item: MapMenuItem) {
        if item == .status {
            // Medium by default, large at the accessibility text sizes.
            statusDetent = dynamicTypeSize.isAccessibilitySize ? .large : .medium
            showStatus = true
        } else {
            path.append(item)
        }
    }

    @ViewBuilder private func destination(_ item: MapMenuItem) -> some View {
        switch item {
        case .zones: FeatureHost.entry(ZonesFeature.self, model.environment)
        case .importData: FeatureHost.entry(ImportFeature.self, model.environment)
        // Never pushed: open(_:) routes Status to the sheet; this case only completes the switch.
        case .status: EmptyView()
        }
    }
}

/// The cards over the map: "Restoring zones" on a fresh install waiting for its zones (DEC-062), and the lost
/// pairing. They stop short of the speed button at the bottom right, so it stays reachable, and sit above
/// the speed legend, which the map draws in the same corner while speed colouring is on (the shell cannot see
/// that switch).
private struct MapCards: View {
    let model: AppModel
    let pair: () -> Void
    let addZones: () -> Void
    /// The legend's height and its gap, growing with the text size as the legend does.
    @ScaledMetric(relativeTo: .caption) private var legendClearance = TTSpace.xl * 4

    var body: some View {
        VStack(alignment: .leading, spacing: TTSpace.m) {
            if !model.zonesSettled {
                ZoneRestoreCard(
                    zones: model.environment.zones, addZones: addZones,
                    choose: { model.chooseWithoutZones(startWithoutZones: $0) }, doneAdding: { model.doneAddingZones() })
            }
            if let loss = model.router.pairingLoss {
                PairingCard(loss: loss, pair: pair)
            }
        }
        .padding(.leading, TTLayout.mapEdgeInset)
        .padding(.bottom, TTLayout.mapEdgeInset + legendClearance)
        .padding(.trailing, TTLayout.floatingButton + TTLayout.mapEdgeInset + TTSpace.s)
    }
}

/// Over the cached map while the pairing is lost: why, and a Pair button.
private struct PairingCard: View {
    let loss: PairingLoss
    let pair: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: TTSpace.m) {
            Text(loss.cardText)
                .font(TTType.bannerBody)
                .foregroundStyle(Color.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Pair", action: pair)
                .buttonStyle(CapsuleButtonStyle(height: TTLayout.minimumTapTarget))
                .accessibilityIdentifier("pairing.card.pair")
        }
        .padding(TTSpace.cardPadding)
        .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.floating, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pairing.card")
    }
}

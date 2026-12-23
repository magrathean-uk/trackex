import SwiftUI
import TrackexUI

/// The Pair card over the Map tab while the phone has no working pairing: after "Set Up Later" on first run
/// (DESIGN.md, "First run": the map then shows its Pair card) and after a pairing was lost. Pair opens the
/// pairing sheet; the card goes once the pairing works. It also shows for the last two weeks of a pairing that cannot renew
/// itself any more. Not in sample data, which has its own way to a hub.
struct MapPairCard: View {
    let model: AppModel
    /// Told the height the card covers at the bottom of the map (zero when it goes), so the map lifts its controls.
    var onInset: (CGFloat) -> Void = { _ in }
    @State private var pairing = false

    static func isShown(loss: PairingLoss?, sampleData: Bool) -> Bool {
        loss != nil && !sampleData
    }

    private var loss: PairingLoss? { model.router.pairingLoss }

    private var text: String? {
        if let loss { return Self.isShown(loss: loss, sampleData: DemoMode.isOnNow) ? loss.cardText : nil }
        return model.pairingEndsSoon.map(PairingEnd.cardText)
    }

    var body: some View {
        if let text {
            HStack(spacing: MagraSpace.m) {
                Image(systemName: "link.badge.plus")
                    .foregroundStyle(MagraColor.warning)
                    .accessibilityHidden(true)
                Text(text)
                    .font(MagraType.body)
                    .foregroundStyle(MagraColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(loss == .notPaired ? "Pair" : "Pair Again") { pairing = true }
                    .buttonStyle(.glassProminent)
                    .fixedSize()
                    .accessibilityIdentifier("map.pairCard.pair")
            }
            .padding(MagraSpace.cardPadding)
            .trackexFloatingSurface(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
            .padding(.horizontal, MagraSpace.screenPadding)
            .padding(.bottom, MagraSpace.s)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onInset($0) }
            .onDisappear { onInset(0) }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("map.pairCard")
            .pairingSheet(isPresented: $pairing, model: model)
        }
    }
}

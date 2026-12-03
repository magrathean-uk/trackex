import SwiftUI
import TrackexUI

/// The Pair card over the Map tab while the phone has no working pairing: after "Set up later" on first run
/// (DESIGN.md, "First run": the map then shows its Pair card) and after a pairing was lost. Pair opens the
/// pairing sheet; the card goes once the pairing works. Not in sample data, which has its own way to a hub.
struct MapPairCard: View {
    let model: AppModel
    @State private var pairing = false

    static func isShown(loss: PairingLoss?, sampleData: Bool) -> Bool {
        loss != nil && !sampleData
    }

    var body: some View {
        if let loss = model.router.pairingLoss, Self.isShown(loss: loss, sampleData: DemoMode.isOnNow) {
            HStack(spacing: MagraSpace.m) {
                Image(systemName: "link.badge.plus")
                    .foregroundStyle(Color.statusPending)
                    .accessibilityHidden(true)
                Text(loss.cardText)
                    .font(MagraType.body)
                    .foregroundStyle(Color.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(loss == .notPaired ? "Pair" : "Pair again") { pairing = true }
                    .buttonStyle(CapsuleButtonStyle(kind: .control, height: MagraLayout.minimumTapTarget))
                    .fixedSize()
                    .accessibilityIdentifier("map.pairCard.pair")
            }
            .padding(MagraSpace.cardPadding)
            .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
            .padding(.horizontal, MagraSpace.screenPadding)
            .padding(.bottom, MagraSpace.s)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("map.pairCard")
            .pairingSheet(isPresented: $pairing, model: model)
        }
    }
}

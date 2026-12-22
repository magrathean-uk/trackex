import AVFoundation
import CoreImage
import ImageIO
import PhotosUI
import SwiftUI
import TrackexCore
import TrackexHubClient
import TrackexUI
import UIKit
import VisionKit

extension PairingLoss {
    /// The line on the card over the map; its Pair Again button carries the action, so the line does not.
    var cardText: String {
        switch self {
        case .notPaired: "Pair with your hub to see your history."
        case .expiredOrRevoked: "Your pairing expired or was revoked."
        case .certificateChanged: "The hub's certificate has changed."
        }
    }

    /// The Status headline while the pairing is lost.
    var headline: String {
        switch self {
        case .notPaired: "Not paired"
        case .expiredOrRevoked: "Pairing expired"
        case .certificateChanged: "Hub certificate changed"
        }
    }

    /// The line above the invitation field, when pairing was lost rather than never done. The sheet's next line
    /// already says to create an invitation on the hub.
    var pairingLine: String? {
        switch self {
        case .notPaired: nil
        case .expiredOrRevoked, .certificateChanged: cardText
        }
    }
}

/// Pairing by scanning the invitation's QR code with the camera, picking a picture of it, or pasting
/// the invitation. First run shows it as a step; a lost pairing shows it as a sheet with "Not Now".
struct PairingView: View {
    let model: AppModel
    let reason: PairingLoss?
    let notNow: (() -> Void)?
    let paired: () async -> Void
    @State var text = ""
    @State var photo: PhotosPickerItem?
    @State var error: String?
    @State var cameraBlocked = false
    @State var scanning = false
    @State var scanIgnoredOther = false
    @State var busy = false
    @State var inputTurn = InvitationInputTurn()
    /// The hub granted the pairing but this iPhone could not save it: Retry save stores that grant.
    @State var retrySave = false
    /// The raw invitation text is behind Edit once it reads as an invitation; this opens it.
    @State var editing = false
    /// Pairing failed because Local Network access is refused: Open Settings is offered beside the message.
    @State var localNetworkBlocked = false
    /// The photo being read; replaced by the next pick, paste or scan, which cancels it.
    @State var photoTask: Task<Void, Never>?
    @State var readingPhoto = false
    /// Two or more invitations in one photo, until the person chooses.
    @State var photoChoices: [String] = []

    init(model: AppModel, reason: PairingLoss? = nil, notNow: (() -> Void)? = nil, paired: @escaping () async -> Void) {
        self.model = model
        self.reason = reason
        self.notNow = notNow
        self.paired = paired
    }

    var body: some View {
        ScrollView {
            VStack(spacing: MagraSpace.l) {
                OnboardingGlyph(symbol: "link")
                    .padding(.bottom, MagraSpace.m)
                Text("Pair with your hub")
                    .font(MagraType.sheetTitle)
                    .foregroundStyle(MagraColor.text)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                if let line = reason?.pairingLine {
                    Text(line)
                        .font(MagraType.body)
                        .foregroundStyle(MagraColor.warning)
                        .multilineTextAlignment(.center)
                }
                Text("Create an invitation on your hub.")
                    .font(MagraType.insight)
                    .foregroundStyle(MagraColor.text2)
                    .multilineTextAlignment(.center)
                // N5: the camera leads, as the headline says; the field shows what was scanned or pasted, and paste
                // and a picture are the fallbacks under it.
                scanButton
                    .padding(.top, MagraSpace.s)
                invitationInputArea
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: MagraSpace.m) { fallbackButtons }
                    VStack(spacing: MagraSpace.xs) { fallbackButtons }
                }
                .buttonStyle(.borderless)
                if readingPhoto {
                    ProgressView("Reading the photo")
                        .accessibilityIdentifier("pairing.reading")
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(MagraType.body)
                        .foregroundStyle(MagraColor.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("pairing.error")
                }
                if localNetworkBlocked {
                    Button("Open Settings") { PermissionRequester.openSystemSettings() }
                        .trackexSecondaryAction()
                        .accessibilityIdentifier("pairing.localNetworkSettings")
                }
                if retrySave {
                    Button("Retry Save") { retry() }
                        .trackexSecondaryAction(tint: MagraColor.danger)
                        .disabled(busy)
                        .accessibilityIdentifier("pairing.retrySave")
                }
                if cameraBlocked {
                    Button("Open Settings") { PermissionRequester.openSystemSettings() }
                        .trackexSecondaryAction()
                }
            }
            .padding(.horizontal, MagraSpace.xl)
            .padding(.top, MagraSpace.xl)
            .magraReadableColumn()
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaBar(edge: .bottom) {
            Button(busy ? "Pairing" : "Pair") { pair() }
                .trackexPrimaryAction()
                .disabled(busy || !canPair)
                .padding(.horizontal, MagraSpace.xl)
                .padding(.vertical, MagraSpace.s)
                .magraReadableColumn()
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let notNow {
                ToolbarItem(placement: .cancellationAction) { Button("Not Now", action: notNow) }
            }
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photoTask?.cancel()
            photoTask = Task { await scan(item) }
        }
        .onChange(of: text) { editing = editing && !text.isEmpty }
        .invitationChoice($photoChoices) { code in
            _ = inputTurn.next()
            text = code
            editing = false
            error = nil
        }
        .onDisappear { photoTask?.cancel() }
        .sheet(isPresented: $scanning) {
            NavigationStack {
                QRScannerView(
                    accepts: InvitationInput.isInvitation,
                    ignored: { scanIgnoredOther = true },
                    found: { code in
                        _ = inputTurn.next()
                        photoTask?.cancel()
                        text = code
                        editing = false
                        error = nil
                        scanning = false
                    },
                    failed: { failure in
                        error = PairingMessage.cameraText(for: failure)
                        scanning = false
                    }
                )
                .ignoresSafeArea()
                .safeAreaInset(edge: .bottom) { scanHint }
                .navigationTitle("Scan the invitation")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { scanning = false } }
                }
            }
            // The camera viewfinder stays dark in either appearance: a light bar over a live camera feed glares.
            .preferredColorScheme(.dark)
        }
    }

    private func pair() {
        let invitation: HubInvitation
        do {
            invitation = try InvitationInput.parse(text)
        } catch {
            self.error = String(describing: error)
            return
        }
        busy = true
        localNetworkBlocked = false
        Task {
            settle(await model.pairFailure(invitation), hubHost: invitation.hubURL.host())
            busy = false
        }
    }

    /// Stores the grant the hub already gave, without the invitation (it may have expired since).
    private func retry() {
        busy = true
        Task {
            settle(await model.retryPairingSave(), hubHost: nil)
            busy = false
        }
    }

    /// The outcome: success closes the sheet; a failure is explained as first setup explains it, including a
    /// refused Local Network prompt (`PairingFailureAdvice`), and Retry Save stays for a grant that was not saved.
    private func settle(_ failure: (any Error)?, hubHost: String?) {
        retrySave = failure is HubPairingNotSaved
        guard let failure else {
            error = nil
            localNetworkBlocked = false
            Task { await paired() }
            return
        }
        Task {
            let advice = await PairingFailureAdvice.resolve(
                failure, hubHost: hubHost, localNetworkDenied: { await LocalNetworkProbe.isDenied() })
            error = advice.message
            localNetworkBlocked = advice.opensSettings
        }
    }
}

extension View {
    /// A sheet with the pairing screen and "Not Now", for a lost pairing; it closes once pairing works.
    func pairingSheet(isPresented: Binding<Bool>, model: AppModel) -> some View {
        sheet(isPresented: isPresented) {
            NavigationStack {
                PairingView(
                    model: model, reason: model.router.pairingLoss, notNow: { isPresented.wrappedValue = false },
                    paired: { isPresented.wrappedValue = false })
            }
            .accessibilityIdentifier("pairing.sheet")
            // Full height: it holds the invitation field and the keyboard.
            .presentationDetents([.large])
        }
    }
}

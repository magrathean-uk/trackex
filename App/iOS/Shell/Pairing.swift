import AVFoundation
import CoreImage
import PhotosUI
import SwiftUI
import TrackexCore
import TrackexHubClient
import TrackexUI
import UIKit
import VisionKit

/// Turns pasted text or a QR code image into a `HubInvitation` (the JSON line `trackex-hub invite` prints).
enum InvitationInput {
    /// What a pasted, scanned or picked piece of text amounts to. An expired invitation is told apart from
    /// something that is not an invitation at all, so first run can ask for a fresh one instead of an error.
    enum Intake: Equatable {
        case ready(HubInvitation)
        case expired
        case unrecognised(Failure)
    }

    enum Failure: Error, Equatable, CustomStringConvertible {
        case empty
        case unreadable
        case expired
        case noCode
        case tooLong
        case photoTooLarge

        var description: String {
            switch self {
            case .empty: "Paste the invitation or scan its QR code."
            case .tooLong: "This is too long to be a Trackex invitation. Paste only the line your hub printed."
            case .photoTooLarge: "That picture is too large. Take a screenshot of the QR code and choose that."
            case .unreadable: "This is not a Trackex invitation. Paste the whole line your hub printed, or scan its QR code."
            case .expired: "This invitation has expired. Create a new one on your hub."
            case .noCode: "No QR code was found in that image."
            }
        }
    }

    /// Ceilings checked before any parsing: an invitation line is about 200 bytes; a photo of its QR code
    /// needs nothing like a 48 megapixel or 25 MB image.
    static let maxTextBytes = 4096
    static let maxPhotoBytes = 25 * 1024 * 1024
    static let maxPhotoPixels = 48_000_000

    static func parse(_ text: String, now: Date = Date()) throws -> HubInvitation {
        guard text.utf8.count <= maxTextBytes else { throw Failure.tooLong }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.empty }
        let invitation: HubInvitation
        do {
            invitation = try HubInvitation(invitationJSON: Data(trimmed.utf8))
        } catch {
            throw Failure.unreadable
        }
        guard invitation.expiresAt > now else { throw Failure.expired }
        return invitation
    }

    static func intake(_ text: String, now: Date = Date()) -> Intake {
        do {
            return .ready(try parse(text, now: now))
        } catch Failure.expired {
            return .expired
        } catch let failure as Failure {
            return .unrecognised(failure)
        } catch {
            return .unrecognised(.unreadable)
        }
    }

    /// Whether a scanned code is a Trackex invitation. Only its shape counts: an expired invitation is still
    /// accepted here, so Pair then says it has expired, rather than the scanner ignoring it.
    static func isInvitation(_ text: String) -> Bool {
        guard text.utf8.count <= maxTextBytes else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (try? HubInvitation(invitationJSON: Data(trimmed.utf8))) != nil
    }

    /// The text of the first QR code in an image.
    /// The byte count and the pixel count (read from the image header, before any decoding) are checked first.
    static func qrText(in imageData: Data) throws -> String {
        try checkPhotoSize(imageData)
        guard let image = CIImage(data: imageData),
              let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]),
              let text = detector.features(in: image).compactMap({ ($0 as? CIQRCodeFeature)?.messageString }).first
        else { throw Failure.noCode }
        return text
    }
}

extension PairingLoss {
    /// The line on the card over the map.
    var cardText: String {
        switch self {
        case .notPaired: "Pair with your hub to see your history."
        case .expiredOrRevoked: "Your pairing expired or was revoked. Pair again."
        case .certificateChanged: "The hub's certificate has changed. Pair again."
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

    /// The line above the invitation field, when pairing was lost rather than never done.
    var pairingLine: String? {
        switch self {
        case .notPaired: nil
        case .expiredOrRevoked: "Your pairing expired or was revoked. Create a new invitation on the hub."
        case .certificateChanged: "The hub's certificate has changed. Create a new invitation on the hub."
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
    @State private var text = ""
    @State private var photo: PhotosPickerItem?
    @State private var error: String?
    @State private var cameraBlocked = false
    @State private var scanning = false
    @State private var scanIgnoredOther = false
    @State private var busy = false
    @State private var inputTurn = InvitationInputTurn()
    /// The hub granted the pairing but this iPhone could not save it: Retry save stores that grant.
    @State private var retrySave = false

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
                Text("Create an invitation on your hub, then scan its QR code with the camera or paste the line it prints.")
                    .font(MagraType.insight)
                    .foregroundStyle(MagraColor.text2)
                    .multilineTextAlignment(.center)
                // N5: the camera leads, as the headline says; the field shows what was scanned or pasted, and paste
                // and a picture are the fallbacks under it.
                scanButton
                    .padding(.top, MagraSpace.s)
                invitationField
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: MagraSpace.m) { fallbackButtons }
                    VStack(spacing: MagraSpace.xs) { fallbackButtons }
                }
                .buttonStyle(MagraLinkButtonStyle())
                .font(MagraType.bodyEmphasized)
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(MagraType.body)
                        .foregroundStyle(MagraColor.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if retrySave {
                    Button("Retry Save") { retry() }
                        .buttonStyle(MagraSecondaryButtonStyle(tint: .danger))
                        .disabled(busy)
                        .accessibilityIdentifier("pairing.retrySave")
                }
                if cameraBlocked {
                    Button("Open Settings") { PermissionRequester.openSystemSettings() }
                        .buttonStyle(MagraSecondaryButtonStyle())
                }
            }
            .padding(.horizontal, MagraSpace.xl)
            .padding(.top, MagraSpace.xl)
            .magraReadableColumn()
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            Button(busy ? "Pairing" : "Pair") { pair() }
                .buttonStyle(TrackexPrimaryButtonStyle())
                .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .padding(.horizontal, MagraSpace.xl)
                .padding(.top, MagraSpace.s)
                .padding(.bottom, MagraSpace.sheetBottomPadding)
                .magraReadableColumn()
                .background(MagraColor.ground)
        }
        .background(MagraColor.ground)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(MagraColor.ground, for: .navigationBar)
        .toolbar {
            if let notNow {
                ToolbarItem(placement: .cancellationAction) { Button("Not Now", action: notNow) }
            }
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task { await scan(item) }
        }
        .sheet(isPresented: $scanning) {
            NavigationStack {
                QRScannerView(
                    accepts: InvitationInput.isInvitation,
                    ignored: { scanIgnoredOther = true },
                    found: { code in
                        _ = inputTurn.next()
                        text = code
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

    /// Under the camera: what to point at, and after another kind of code, that it was ignored.
    private var scanHint: some View {
        Text(scanIgnoredOther
            ? "That is not a Trackex invitation. Point the camera at the invitation's QR code on your hub."
            : "Point the camera at the invitation's QR code on your hub.")
            .font(MagraType.body)
            .foregroundStyle(MagraColor.text)
            .multilineTextAlignment(.center)
            .padding(MagraSpace.cardPadding)
            .frame(maxWidth: .infinity)
            .background(MagraColor.ground.opacity(0.85))
            .accessibilityIdentifier("pairing.scanHint")
    }

    /// The camera where the device has a scanner, otherwise a picture of the QR code.
    @ViewBuilder private var scanButton: some View {
        if DataScannerViewController.isSupported {
            Button { startCameraScan() } label: {
                Label("Scan QR Code", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity)
            }
            .buttonStyle(MagraSecondaryButtonStyle())
            .accessibilityLabel("Scan the QR code with the camera")
            .accessibilityIdentifier("pairing.scan")
        } else {
            PhotosPicker(selection: $photo, matching: .images) {
                Label("Scan a Picture", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity)
            }
            .buttonStyle(MagraSecondaryButtonStyle())
            .accessibilityLabel("Scan a QR code picture")
        }
    }

    /// Paste, and a picture of the QR code where the camera leads.
    @ViewBuilder private var fallbackButtons: some View {
        Button("Paste Invitation") {
            _ = inputTurn.next()
            text = UIPasteboard.general.string ?? ""
        }
        .frame(minHeight: MagraLayout.minimumTapTarget)
        .accessibilityIdentifier("pairing.paste")
        if DataScannerViewController.isSupported {
            PhotosPicker(selection: $photo, matching: .images) { Text("Choose Photo") }
                .frame(minHeight: MagraLayout.minimumTapTarget)
                .accessibilityLabel("Pick a picture of the QR code")
        }
    }

    /// The invitation in monospace on a fully rounded raised card (screens.html `.codefield`). The
    /// visible label is gone; the accessibility label keeps `textFields["Invitation"]` for the UI test.
    private var invitationField: some View {
        TextField("Paste the invitation", text: $text, axis: .vertical)
            // magra-allow: truncation the field grows from 3 to 8 lines and scrolls past that; no text is cut.
            .lineLimit(3...8)
            .font(MagraType.code)
            .foregroundStyle(MagraColor.text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .textFieldStyle(.plain)
            .padding(MagraSpace.cardPadding)
            .frame(maxWidth: .infinity, minHeight: Self.fieldMinHeight, alignment: .topLeading)
            .background(MagraColor.card, in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
            .accessibilityLabel("Invitation")
            .accessibilityIdentifier("Invitation")
    }

    /// The card's minimum height (screens.html `.codefield`: 96 px).
    private static let fieldMinHeight: CGFloat = 96

    /// Asks for the camera the first time, then opens the live scanner; says what to do when it cannot.
    private func startCameraScan() {
        Task {
            let access = await CameraAccess.request()
            error = access.message
            cameraBlocked = access == .denied
            guard access == .ready else { return }
            scanIgnoredOther = false
            scanning = true
        }
    }

    private func scan(_ item: PhotosPickerItem) async {
        let turn = inputTurn.next()
        let typed = text
        photo = nil
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else { throw InvitationInput.Failure.noCode }
            // Read after the await: something pasted, scanned or typed meanwhile is newer and stays.
            guard inputTurn.isCurrent(turn), text == typed else { return }
            text = try InvitationInput.qrText(in: data)
            error = nil
        } catch {
            guard inputTurn.isCurrent(turn), text == typed else { return }
            self.error = String(describing: error)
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
        Task {
            settle(await model.pairFailure(invitation))
            busy = false
        }
    }

    /// Stores the grant the hub already gave, without the invitation (it may have expired since).
    private func retry() {
        busy = true
        Task {
            settle(await model.retryPairingSave())
            busy = false
        }
    }

    private func settle(_ failure: (any Error)?) {
        retrySave = failure is HubPairingNotSaved
        guard let failure else {
            error = nil
            Task { await paired() }
            return
        }
        error = AppModel.message(for: failure)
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
            .presentationBackground(MagraColor.ground)
        }
    }
}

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

/// What the pairing screen says when pairing fails: plain words, never a raw code or Swift error text.
enum PairingMessage {
    static func text(for error: any Error) -> String {
        switch error {
        case let HubError.rejected(status, code, _) where status == 401 && code == "invitation_invalid":
            "This invitation was already used or has expired. Create a new one on your hub."
        case let HubError.rejected(status, code, _) where status == 429 || code == "too_many_attempts":
            tooManyAttempts
        case is HubPairingSuperseded:
            "A newer pairing replaced this one."
        case is HubPairingNotSaved:
            "The hub accepted this invitation but this iPhone could not save the pairing. Try again to save it. "
                + "If that fails after restarting Trackex, create a new invitation on your hub."
        case HubError.rejected, HubError.unauthorized, HubError.notPaired:
            "The hub did not accept the invitation. Create a new one on your hub."
        case HubError.pinMismatch:
            "The hub's certificate does not match the invitation. Create a new invitation on your hub."
        case HubError.unreachable:
            "The hub cannot be reached. Check that it is on and on the same network as this iPhone. "
                + "Away from home, connect with Tailscale or WireGuard first."
        case HubError.server, HubError.malformedReply:
            "The hub answered unexpectedly. Try again."
        default:
            "Pairing did not work. Try again."
        }
    }

    /// The hub's pairing back-off (429 `too_many_attempts`).
    static let tooManyAttempts = "Too many attempts. Wait a minute and try again."

    static let cameraRestricted =
        "The camera is restricted on this iPhone, so Trackex cannot scan. Paste the invitation or choose a photo of its QR code."

    /// Why the live scanner could not start.
    static func cameraText(for error: any Error) -> String {
        if (error as? DataScannerViewController.ScanningUnavailable) == .cameraRestricted { return cameraRestricted }
        return "The camera could not start. Paste the invitation or choose a photo of its QR code."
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
/// the invitation. First run shows it as a step; a lost pairing shows it as a sheet with "Not now".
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

    init(model: AppModel, reason: PairingLoss? = nil, notNow: (() -> Void)? = nil, paired: @escaping () async -> Void) {
        self.model = model
        self.reason = reason
        self.notNow = notNow
        self.paired = paired
    }

    var body: some View {
        ScrollView {
            VStack(spacing: TTSpace.l) {
                OnboardingGlyph(symbol: "link")
                    .padding(.bottom, TTSpace.m)
                Text("Pair with your hub")
                    .font(TTType.pageTitle)
                    .foregroundStyle(Color.textPrimary)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                if let line = reason?.pairingLine {
                    Text(line)
                        .font(TTType.bodyText)
                        .foregroundStyle(Color.statusPending)
                        .multilineTextAlignment(.center)
                }
                Text("Create an invitation on your hub, then scan its QR code with the camera or paste the line it prints.")
                    .font(TTType.bodyText)
                    .foregroundStyle(Color.textSecondary)
                    .multilineTextAlignment(.center)
                invitationField
                    .padding(.top, TTSpace.s)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: TTSpace.m) { inputButtons }
                    VStack(spacing: TTSpace.m) { inputButtons }
                }
                .buttonStyle(CapsuleButtonStyle(kind: .control, height: TTLayout.minimumTapTarget))
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(TTType.bodyText)
                        .foregroundStyle(Color.statusError)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if cameraBlocked {
                    Button("Open Settings") { PermissionRequester.openSystemSettings() }
                        .buttonStyle(CapsuleButtonStyle(kind: .control, height: TTLayout.minimumTapTarget))
                }
            }
            .padding(.horizontal, TTSpace.screenPadding * 2)
            .padding(.top, TTSpace.xl)
            .frame(maxWidth: TTLayout.contentMaxWidth)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            Button(busy ? "Pairing" : "Pair") { pair() }
                .buttonStyle(CapsuleButtonStyle())
                .disabled(busy || text.isEmpty)
                .padding(.horizontal, TTSpace.screenPadding * 2)
                .padding(.vertical, TTSpace.s)
                .background(Color.surfaceBase)
        }
        .background(Color.surfaceBase)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color.surfaceBase, for: .navigationBar)
        .toolbar {
            if let notNow {
                ToolbarItem(placement: .cancellationAction) { Button("Not now", action: notNow) }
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
            .preferredColorScheme(.dark)
        }
    }

    /// Under the camera: what to point at, and after another kind of code, that it was ignored.
    private var scanHint: some View {
        Text(scanIgnoredOther
            ? "That is not a Trackex invitation. Point the camera at the invitation's QR code on your hub."
            : "Point the camera at the invitation's QR code on your hub.")
            .font(TTType.bodyText)
            .foregroundStyle(Color.textPrimary)
            .multilineTextAlignment(.center)
            .padding(TTSpace.cardPadding)
            .frame(maxWidth: .infinity)
            .background(Color.surfaceBase.opacity(0.85))
            .accessibilityIdentifier("pairing.scanHint")
    }

    /// Paste, the camera where the device has a scanner, and the photo picker as the fallback.
    @ViewBuilder private var inputButtons: some View {
        Button("Paste") {
            _ = inputTurn.next()
            text = UIPasteboard.general.string ?? ""
        }
        if DataScannerViewController.isSupported {
            Button("Scan") { startCameraScan() }
                .accessibilityLabel("Scan the QR code with the camera")
                .accessibilityIdentifier("pairing.scan")
            PhotosPicker(selection: $photo, matching: .images) {
                Text("Picture").accessibilityLabel("Pick a picture of the QR code")
            }
        } else {
            PhotosPicker(selection: $photo, matching: .images) {
                Text("Scan").accessibilityLabel("Scan a QR code picture")
            }
        }
    }

    /// The invitation in monospace on a fully rounded raised card (screens.html `.codefield`). The
    /// visible label is gone; the accessibility label keeps `textFields["Invitation"]` for the UI test.
    private var invitationField: some View {
        TextField("Paste the invitation", text: $text, axis: .vertical)
            .lineLimit(3...8)
            .font(TTType.code)
            .foregroundStyle(Color.textPrimary)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .textFieldStyle(.plain)
            .padding(TTSpace.cardPadding)
            .frame(maxWidth: .infinity, minHeight: Self.fieldMinHeight, alignment: .topLeading)
            .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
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
            if let failure = await model.pair(invitation) {
                error = failure
            } else {
                error = nil
                await paired()
            }
            busy = false
        }
    }
}

extension View {
    /// A sheet with the pairing screen and "Not now", for a lost pairing; it closes once pairing works.
    func pairingSheet(isPresented: Binding<Bool>, model: AppModel) -> some View {
        sheet(isPresented: isPresented) {
            NavigationStack {
                PairingView(
                    model: model, reason: model.router.pairingLoss, notNow: { isPresented.wrappedValue = false },
                    paired: { isPresented.wrappedValue = false })
            }
            .accessibilityIdentifier("pairing.sheet")
            .presentationBackground(Color.surfaceBase)
        }
    }
}

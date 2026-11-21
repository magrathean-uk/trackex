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
    enum Failure: Error, Equatable, CustomStringConvertible {
        case empty
        case unreadable
        case expired
        case noCode

        var description: String {
            switch self {
            case .empty: "Paste the invitation or scan its QR code."
            case .unreadable: "This is not a trackex invitation. Paste the whole line `trackex-hub invite` printed."
            case .expired: "This invitation has expired. Create a new one with `trackex-hub invite`."
            case .noCode: "No QR code was found in that image."
            }
        }
    }

    static func parse(_ text: String, now: Date = Date()) throws -> HubInvitation {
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

    /// Whether a scanned code is a trackex invitation. Only its shape counts: an expired invitation is still
    /// accepted here, so Pair then says it has expired, rather than the scanner ignoring it.
    static func isInvitation(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (try? HubInvitation(invitationJSON: Data(trimmed.utf8))) != nil
    }

    /// The text of the first QR code in an image.
    static func qrText(in imageData: Data) throws -> String {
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
            "This invitation was already used or has expired. Run `trackex-hub invite` again."
        case HubError.rejected, HubError.unauthorized, HubError.notPaired:
            "The hub did not accept the invitation. Run `trackex-hub invite` again."
        case HubError.pinMismatch:
            "The hub's certificate does not match the invitation. Run `trackex-hub invite` again."
        case HubError.unreachable:
            "The hub cannot be reached. Check that WireGuard is connected."
        case HubError.server, HubError.malformedReply:
            "The hub answered unexpectedly. Try again."
        default:
            "Pairing did not work. Try again."
        }
    }

    static let cameraRestricted = "The camera is restricted on this iPhone, so trackex cannot scan. Paste the invitation instead."

    /// Why the live scanner could not start.
    static func cameraText(for error: any Error) -> String {
        if (error as? DataScannerViewController.ScanningUnavailable) == .cameraRestricted { return cameraRestricted }
        return "The camera could not start. Paste the invitation instead."
    }
}

extension PairingLoss {
    /// The one loss the Sync sheet shows: the router's, else the one a saved-copy read already found, so
    /// the headline, caption and Pair action never disagree while the router catches up.
    static func resolved(router: PairingLoss?, history: HistoryFreshness?) -> PairingLoss? {
        if let router { return router }
        guard let history, history.isSavedCopy else { return nil }
        switch history.cause {
        case .notPaired?: return .notPaired
        case .unauthorized?: return .expiredOrRevoked
        case .pinMismatch?: return .certificateChanged
        case .slow?, .unreachable?, nil: return nil
        }
    }

    /// The line on the card over the map.
    var cardText: String {
        switch self {
        case .notPaired: "Pair with your hub to see your history."
        case .expiredOrRevoked: "Your pairing expired or was revoked. Pair again."
        case .certificateChanged: "The hub's certificate has changed. Pair again."
        }
    }

    /// The Sync sheet's headline while the pairing is lost.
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
                Text("Run `trackex-hub invite` on the hub, then scan its QR code with the camera or paste the line it prints.")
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
            ? "That is not a trackex invitation. Point the camera at the QR code from `trackex-hub invite`."
            : "Point the camera at the QR code from `trackex-hub invite`.")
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
        Button("Paste") { text = UIPasteboard.general.string ?? "" }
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
            cameraBlocked = false
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .notDetermined:
                guard await AVCaptureDevice.requestAccess(for: .video) else { return blockCamera() }
            case .denied:
                return blockCamera()
            case .restricted:
                // Screen Time or a device profile: the Settings page cannot change it.
                error = PairingMessage.cameraRestricted
                return
            default:
                break
            }
            guard DataScannerViewController.isAvailable else {
                error = "The camera cannot scan here. Paste the invitation instead."
                return
            }
            error = nil
            scanIgnoredOther = false
            scanning = true
        }
    }

    private func blockCamera() {
        error = "Camera access is off for trackex. Turn it on in Settings, or paste the invitation."
        cameraBlocked = true
    }

    private func scan(_ item: PhotosPickerItem) async {
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else { throw InvitationInput.Failure.noCode }
            text = try InvitationInput.qrText(in: data)
            error = nil
        } catch {
            self.error = String(describing: error)
        }
        photo = nil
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

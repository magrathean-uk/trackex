import PhotosUI
import SwiftUI
import TrackexCore
import TrackexHubClient
import TrackexUI
import UIKit
import VisionKit

// Page 5 of first run (docs/design/DESIGN.md, "First run"; mockups `#scan`, `#confirm`, `#expired`, `#paired`):
// the inline camera scan with paste and photo beside it, a confirmation card with the hub's host and the start
// of its certificate fingerprint, and the two ways the page can stop short: an expired invitation, and an
// iPhone that is already paired.

/// Page 5: pair with the hub. `alreadyPaired` (Back from the connection test after pairing) shows "Already paired"
/// and Continue: the invitation is single use, so it is never redeemed twice. `onContinue` reads the pairing
/// again and moves on only when paired.
struct OnboardingConnectPage: View {
    /// The page's own sub-steps. The invitation is only redeemed from `.confirm`, by the person's tap.
    private enum Step: Equatable {
        case scan
        case confirm(HubInvitation)
        case expired
    }

    let model: AppModel
    let alreadyPaired: Bool
    let onContinue: @MainActor () async -> Void
    let onSetUpLater: @MainActor () async -> Void
    @State private var step = Step.scan
    @State private var scanning = false
    @State private var scanIgnoredOther = false
    @State private var cameraStopped = false
    @State private var cameraBlocked = false
    @State private var pasting = false
    @State private var text = ""
    @State private var photo: PhotosPickerItem?
    @State private var error: String?
    /// Set once this page has paired: from then on it only offers Continue, so a second tap on Pair cannot
    /// redeem the same invitation again.
    @State private var justPaired = false
    /// The latest piece of input: a slow photo read never replaces a newer paste or scan.
    @State private var inputTurn = InvitationInputTurn()
    /// Pairing failed because Local Network access is refused: the confirmation card offers Open Settings.
    @State private var localNetworkBlocked = false
    /// The hub granted the pairing but this iPhone could not save it: Retry save stores that grant.
    @State private var retrySave = false

    init(model: AppModel, alreadyPaired: Bool, onContinue: @escaping @MainActor () async -> Void,
         onSetUpLater: @escaping @MainActor () async -> Void) {
        self.model = model
        self.alreadyPaired = alreadyPaired
        self.onContinue = onContinue
        self.onSetUpLater = onSetUpLater
    }

    var body: some View {
        Group {
            if alreadyPaired || justPaired {
                pairedPage
            } else {
                switch step {
                case .scan: scanPage
                case let .confirm(invitation): confirmPage(invitation)
                case .expired: expiredPage
                }
            }
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task { await open(item) }
        }
    }

    private var later: OnboardingAction { OnboardingAction("Set Up Later", perform: onSetUpLater) }

    // MARK: Scan

    private var scanPage: some View {
        OnboardingPage(
            symbol: "qrcode.viewfinder", title: "Connect to your hub",
            message: "Point the camera at the invitation shown on your hub.",
            primary: scanPrimary, secondary: later) {
                if pasting {
                    invitationField
                    OnboardingTextButton("Paste from Clipboard", identifier: "onboarding.connect.clipboard") {
                        text = UIPasteboard.general.string ?? ""
                    }
                } else {
                    finder
                    if scanning {
                        Text(scanIgnoredOther
                            ? "That is not a Trackex invitation. Keep the camera on the QR code from your hub."
                            : "Hold the QR code inside the frame.")
                            .font(MagraType.footnote)
                            .foregroundStyle(MagraColor.text2)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("onboarding.scanHint")
                    }
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(MagraType.footnote)
                        .foregroundStyle(MagraColor.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("onboarding.connect.error")
                }
                if cameraBlocked {
                    OnboardingTextButton("Open Settings", identifier: "onboarding.connect.settings") {
                        PermissionRequester.openSystemSettings()
                    }
                }
                fallbacks
            }
    }

    /// The camera is the primary route; with no usable camera (a device without the scanner, or a restricted
    /// camera) paste takes its place. While the paste field is open the primary reviews what was pasted.
    private var scanPrimary: OnboardingAction {
        if pasting {
            return OnboardingAction("Continue", isEnabled: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                review(text)
            }
        }
        if scanning {
            return OnboardingAction("Stop Scanning") { scanning = false }
        }
        if cameraUnusable {
            return OnboardingAction("Paste Invitation") { showPaste() }
        }
        return OnboardingAction("Scan QR Code") { await startScan() }
    }

    private var cameraUnusable: Bool { cameraStopped || !DataScannerViewController.isSupported }

    /// Paste and photo have the same standing as each other, and neither needs the camera.
    private var fallbacks: some View {
        HStack(spacing: MagraSpace.m) {
            if pasting {
                OnboardingTextButton("Use Camera", identifier: "onboarding.connect.camera") {
                    pasting = false
                    error = nil
                }
            } else {
                OnboardingTextButton("Paste Invitation", identifier: "onboarding.connect.paste") { showPaste() }
            }
            PhotosPicker(selection: $photo, matching: .images) {
                Text("Choose Photo")
                    .font(MagraType.label)
                    .foregroundStyle(.tint)
                    .frame(maxWidth: .infinity, minHeight: MagraLayout.minimumTapTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Choose a photo of the QR code")
            .accessibilityIdentifier("onboarding.connect.photo")
        }
    }

    /// The viewfinder card: the live scanner while scanning, otherwise the resting glyph.
    private var finder: some View {
        ZStack {
            if scanning {
                QRScannerView(
                    accepts: InvitationInput.isInvitation,
                    ignored: { scanIgnoredOther = true },
                    found: { code in review(code) },
                    failed: { failure in
                        error = PairingMessage.cameraText(for: failure)
                        cameraStopped = true
                        scanning = false
                    }
                )
                .accessibilityLabel("Camera, looking for the invitation QR code")
            } else {
                Image(systemName: "qrcode.viewfinder")
                    .font(TrackexType.heroSymbol)
                    .imageScale(.large)
                    .foregroundStyle(MagraColor.text2)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: scanning ? Self.scanningHeight : Self.restingHeight)
        .background(MagraColor.card)
        .clipShape(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous)
                .strokeBorder(MagraColor.hairline, lineWidth: MagraLayout.hairlineWidth)
        }
        .accessibilityIdentifier("onboarding.connect.finder")
    }

    private static let restingHeight: CGFloat = 160
    private static let scanningHeight: CGFloat = 300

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
            .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
            .background(MagraColor.card, in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
            .accessibilityLabel("Invitation")
            .accessibilityIdentifier("onboarding.invitation")
    }

    private func showPaste() {
        scanning = false
        error = nil
        pasting = true
    }

    /// Asks for the camera now (not before the person chose to scan), then opens the live scanner.
    private func startScan() async {
        let access = await CameraAccess.request()
        error = access.message
        cameraBlocked = access == .denied
        cameraStopped = access == .restricted || access == .unavailable
        guard access == .ready else { return }
        scanIgnoredOther = false
        pasting = false
        scanning = true
    }

    private func open(_ item: PhotosPickerItem) async {
        let turn = inputTurn.next()
        photo = nil
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else { throw InvitationInput.Failure.noCode }
            // Read after the await: a paste or scan made while the photo loaded is newer and stays.
            guard inputTurn.isCurrent(turn) else { return }
            review(try InvitationInput.qrText(in: data), turn: turn)
        } catch {
            guard inputTurn.isCurrent(turn) else { return }
            self.error = (error as? InvitationInput.Failure)?.description ?? "That photo could not be read."
        }
    }

    /// Scanned, pasted or picked text: an invitation goes to the confirmation card, an expired one asks for a
    /// fresh one, anything else says what it is and leaves the page as it was. `turn` is the photo's turn; a
    /// paste or a scan takes a new one.
    private func review(_ code: String, turn: UInt64? = nil) {
        if turn == nil { _ = inputTurn.next() }
        switch InvitationInput.intake(code) {
        case let .ready(invitation):
            scanning = false
            error = nil
            step = .confirm(invitation)
        case .expired:
            scanning = false
            error = nil
            step = .expired
        case let .unrecognised(failure):
            error = failure.description
        }
    }
}

extension OnboardingConnectPage {
    // MARK: Confirm

    private func confirmPage(_ invitation: HubInvitation) -> some View {
        let summary = InvitationSummary(invitation)
        return OnboardingPage(
            symbol: "link", title: "Confirm your hub",
            message: "Compare the host and the start of its certificate fingerprint with your hub.",
            primary: OnboardingAction("Pair with This Hub") { await pair(invitation) },
            secondary: later,
            back: .action {
                _ = inputTurn.next()
                error = nil
                localNetworkBlocked = false
                step = .scan
            }) {
                OnboardingFactGroup {
                    OnboardingFactRow(symbol: "server.rack", title: summary.host, detail: "Host")
                    OnboardingFactRow(symbol: "lock", title: summary.fingerprintPrefix, detail: "Certificate fingerprint")
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(MagraType.footnote)
                        .foregroundStyle(MagraColor.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("onboarding.connect.error")
                }
                if localNetworkBlocked {
                    OnboardingTextButton("Open Settings", identifier: "onboarding.connect.localNetworkSettings") {
                        PermissionRequester.openSystemSettings()
                    }
                }
                if retrySave {
                    OnboardingTextButton("Retry Save", identifier: "onboarding.connect.retrySave") {
                        Task { await retry() }
                    }
                }
            }
    }

    /// Stores the grant the hub already gave, whatever the invitation's expiry: no new redemption is made.
    private func retry() async {
        if let failure = await model.retryPairingSave() {
            retrySave = failure is HubPairingNotSaved
            error = PairingMessage.text(for: failure)
            return
        }
        retrySave = false
        error = nil
        justPaired = true
        await onContinue()
    }

    private func pair(_ invitation: HubInvitation) async {
        // The card can stay open past the expiry; the hub would only say "used or expired".
        guard invitation.expiresAt > Date() else {
            error = nil
            step = .expired
            return
        }
        localNetworkBlocked = false
        retrySave = false
        if let failure = await model.pairFailure(invitation) {
            retrySave = failure is HubPairingNotSaved
            let advice = await PairingFailureAdvice.resolve(
                failure, hubHost: invitation.hubURL.host(), localNetworkDenied: { await LocalNetworkProbe.isDenied() })
            error = advice.message
            localNetworkBlocked = advice.opensSettings
            return
        }
        error = nil
        justPaired = true
        await onContinue()
    }

    // MARK: Expired and paired

    private var expiredPage: some View {
        OnboardingPage(
            symbol: "clock", title: "Invitation expired",
            message: "Create a new invitation on your hub and scan its QR code.",
            primary: OnboardingAction("Scan New Invitation") {
                _ = inputTurn.next()
                text = ""
                step = .scan
                await startScan()
            },
            secondary: later)
    }

    private var pairedPage: some View {
        let summary = pairedSummary
        return OnboardingPage(
            symbol: "checkmark.circle.fill", title: "Already paired",
            message: summary.map { "This iPhone is paired with \($0.host). Continue to check the connection." }
                ?? "This iPhone is paired with your hub. Continue to check the connection.",
            primary: OnboardingAction("Continue", perform: onContinue)) {
                if let summary {
                    OnboardingFactGroup {
                        OnboardingFactRow(symbol: "lock", title: summary.fingerprintPrefix, detail: "Certificate fingerprint")
                    }
                }
            }
    }

    /// The host and fingerprint of the pairing this phone holds, from the pairing the shell already read.
    private var pairedSummary: InvitationSummary? {
        guard case let .paired(credential)? = model.router.pairing else { return nil }
        return InvitationSummary(hubURL: credential.hubURL, tlsPin: credential.tlsPin)
    }
}

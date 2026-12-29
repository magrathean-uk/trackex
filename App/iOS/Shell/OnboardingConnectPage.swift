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
    /// The latest piece of input, with the photo being read and the Retry Save offer that belong to it.
    @State private var input = PairingInput()
    /// Pairing failed because Local Network access is refused: the confirmation card offers Open Settings.
    @State private var localNetworkBlocked = false
    /// Two or more invitations in one photo, until the person chooses.
    @State private var photoChoices: [String] = []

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
            photo = nil
            open(item)
        }
        .invitationChoice($photoChoices) { review($0) }
        .onDisappear { input.cancelPhoto() }
    }

    private var later: OnboardingAction { OnboardingAction("Set Up Later", perform: onSetUpLater) }

    // MARK: Scan

    private var scanPage: some View {
        OnboardingPage(
            symbol: "qrcode.viewfinder", title: "Connect to your hub",
            primary: scanPrimary, secondary: later) {
                if pasting {
                    invitationField
                    OnboardingTextButton("Paste from Clipboard", identifier: "onboarding.connect.clipboard") {
                        input.replace()
                        error = nil
                        text = UIPasteboard.general.string ?? ""
                    }
                } else if scanning {
                    // The live scanner only: at rest the page hero is the one QR glyph.
                    finder
                    if scanIgnoredOther {
                        Text("That is not a Trackex invitation.")
                            .font(MagraType.footnote)
                            .foregroundStyle(MagraColor.text2)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("onboarding.scanHint")
                    }
                }
                if input.isReadingPhoto {
                    ProgressView("Reading the photo")
                        .accessibilityIdentifier("onboarding.connect.reading")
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

    /// Paste and photo have the same standing as each other, and neither needs the camera. An action the pinned
    /// primary already offers (Paste Invitation with no usable camera) is not repeated here, and Use Camera shows
    /// only where there is a camera to use.
    private var fallbacks: some View {
        HStack(spacing: MagraSpace.m) {
            if pasting {
                if !cameraUnusable {
                    OnboardingTextButton("Use Camera", identifier: "onboarding.connect.camera") {
                        pasting = false
                        error = nil
                    }
                }
            } else if !cameraUnusable {
                OnboardingTextButton("Paste Invitation", identifier: "onboarding.connect.paste") { showPaste() }
            }
            PhotosPicker(selection: $photo, matching: .images) {
                Text("Choose Photo")
            }
            .buttonStyle(.borderless)
            .controlSize(.large)
            .accessibilityLabel("Choose a photo of the QR code")
            .accessibilityIdentifier("onboarding.connect.photo")
        }
    }

    /// The viewfinder card with the live scanner, shown only while scanning.
    private var finder: some View {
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
        .accessibilityLabel("QR code scanner")
        .frame(maxWidth: .infinity)
        .frame(height: Self.scanningHeight)
        // The live camera has no system container: it keeps the app's card corner.
        .clipShape(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
        .accessibilityIdentifier("onboarding.connect.finder")
    }

    private static let scanningHeight: CGFloat = 300

    private var invitationField: some View {
        TextField("Paste the invitation", text: editedText, axis: .vertical)
            // magra-allow: truncation the field grows from 3 to 8 lines and scrolls past that; no text is cut.
            .lineLimit(3...8)
            .font(MagraType.code)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .textFieldStyle(.roundedBorder)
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

    /// What the person types or pastes into the field replaces the input before it.
    private var editedText: Binding<String> {
        Binding(get: { text }, set: { edited in
            guard edited != text else { return }
            input.replace()
            error = nil
            text = edited
        })
    }

    /// A picked photo: read off the main thread and replaced by anything newer. One invitation goes to the
    /// review, several ask which, and anything else says what to do.
    private func open(_ item: PhotosPickerItem) {
        error = nil
        input.readPhoto({ try await InvitationPhoto.choose(from: item) }, finished: { result in
            switch result {
            case let .success(.one(code)): review(code)
            case let .success(.several(codes)): photoChoices = codes
            case let .success(choice): error = InvitationPhoto.message(for: choice)
            case let .failure(failure): error = InvitationPhoto.message(for: failure)
            }
        })
    }

    /// Scanned, pasted or picked text: an invitation goes to the confirmation card, an expired one asks for a
    /// fresh one, anything else says what it is and leaves the page as it was.
    private func review(_ code: String) {
        input.replace()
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
        OnboardingPage(
            symbol: "link", title: "Confirm your hub",
            message: "Check that the host and fingerprint match your hub.",
            primary: OnboardingAction("Pair with This Hub") { await pair(invitation) },
            secondary: later,
            back: .action {
                input.replace()
                error = nil
                localNetworkBlocked = false
                step = .scan
            }) {
                InvitationReviewGroup(invitation: invitation)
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
                if input.offersRetrySave {
                    OnboardingTextButton("Retry Save", identifier: "onboarding.connect.retrySave") {
                        Task { await retry() }
                    }
                }
            }
    }

    /// Stores the grant the hub already gave, whatever the invitation's expiry: no new redemption is made.
    private func retry() async {
        let turn = input.current
        let failure = await model.retryPairingSave()
        input.offerRetrySave(failure is HubPairingNotSaved, for: turn)
        if let failure {
            if input.isCurrent(turn) { error = PairingMessage.text(for: failure) }
            return
        }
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
        let turn = input.current
        input.offerRetrySave(false, for: turn)
        if let failure = await model.pairFailure(invitation) {
            input.offerRetrySave(failure is HubPairingNotSaved, for: turn)
            let advice = await PairingFailureAdvice.resolve(
                failure, hubHost: invitation.hubURL.host(), localNetworkDenied: { await LocalNetworkProbe.isDenied() })
            guard input.isCurrent(turn) else { return }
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
            message: "Create a new one on your hub.",
            primary: OnboardingAction("Scan New Invitation") {
                input.replace()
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
            message: summary?.host,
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

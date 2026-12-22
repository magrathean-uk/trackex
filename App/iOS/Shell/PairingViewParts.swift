import PhotosUI
import SwiftUI
import TrackexCore
import TrackexHubClient
import TrackexUI
import UIKit
import VisionKit

/// The input half of the pairing screen: the camera and picture buttons, the invitation field or its review, and
/// reading a picked photo.
extension PairingView {
    /// Under the camera, after another kind of code: that it was ignored.
    @ViewBuilder var scanHint: some View {
        if scanIgnoredOther {
            Text("That is not a Trackex invitation.")
                .font(MagraType.body)
                .foregroundStyle(MagraColor.text)
                .multilineTextAlignment(.center)
                .padding(MagraSpace.cardPadding)
                .frame(maxWidth: .infinity)
                .trackexFloatingSurface(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
                .padding(.horizontal, MagraSpace.l)
                .accessibilityIdentifier("pairing.scanHint")
        }
    }

    /// The camera where the device has a scanner, otherwise a picture of the QR code.
    @ViewBuilder var scanButton: some View {
        if DataScannerViewController.isSupported {
            Button { startCameraScan() } label: {
                Label("Scan QR Code", systemImage: "qrcode.viewfinder")
            }
            .trackexSecondaryAction(fullWidth: true)
            .accessibilityLabel("Scan QR code")
            .accessibilityIdentifier("pairing.scan")
        } else {
            PhotosPicker(selection: $photo, matching: .images) {
                Label("Scan a Picture", systemImage: "qrcode.viewfinder")
            }
            .trackexSecondaryAction(fullWidth: true)
            .accessibilityLabel("Scan a QR code picture")
        }
    }

    /// Paste, and a picture of the QR code where the camera leads.
    @ViewBuilder var fallbackButtons: some View {
        Button("Paste Invitation") {
            _ = inputTurn.next()
            photoTask?.cancel()
            editing = false
            text = UIPasteboard.general.string ?? ""
        }
        .accessibilityIdentifier("pairing.paste")
        if DataScannerViewController.isSupported {
            PhotosPicker(selection: $photo, matching: .images) { Text("Choose Photo") }
                .accessibilityLabel("Pick a picture of the QR code")
        }
    }

    /// What the text amounts to now, for the review and for whether Pair is offered.
    var intake: InvitationInput.Intake? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : InvitationInput.intake(text)
    }

    var canPair: Bool {
        if case .ready? = intake { return true }
        return false
    }

    /// The same compact review as first setup once the text reads as an invitation, with the raw text behind
    /// Edit; an expired invitation is explained here, before Pair; anything else shows the field.
    @ViewBuilder var invitationInputArea: some View {
        switch intake {
        case let .ready(invitation) where !editing:
            InvitationReviewGroup(invitation: invitation)
            editButton
        case .expired where !editing:
            Label(InvitationInput.Failure.expired.description, systemImage: "clock.badge.exclamationmark")
                .font(MagraType.body)
                .foregroundStyle(MagraColor.danger)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("pairing.expired")
            editButton
        default:
            invitationField
            // Why Pair is not offered yet, once there is something that is not an invitation.
            if case let .unrecognised(failure)? = intake {
                Text(failure.description)
                    .font(MagraType.footnote)
                    .foregroundStyle(MagraColor.text2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("pairing.inputHint")
            }
        }
    }

    var editButton: some View {
        Button("Edit") { editing = true }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("pairing.edit")
    }

    /// The invitation in monospace in the system's rounded text field. The visible label is gone; the
    /// accessibility label keeps `textFields["Invitation"]` for the UI test.
    var invitationField: some View {
        TextField("Paste the invitation", text: $text, axis: .vertical)
            // magra-allow: truncation the field grows from 3 to 8 lines and scrolls past that; no text is cut.
            .lineLimit(3...8)
            .font(MagraType.code)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel("Invitation")
            .accessibilityIdentifier("Invitation")
    }

    /// Asks for the camera the first time, then opens the live scanner; says what to do when it cannot.
    func startCameraScan() {
        Task {
            let access = await CameraAccess.request()
            error = access.message
            cameraBlocked = access == .denied
            guard access == .ready else { return }
            scanIgnoredOther = false
            scanning = true
        }
    }

    /// A picked photo, read off the main thread. Something pasted, scanned or typed meanwhile is newer and stays;
    /// a newer pick cancels this read.
    func scan(_ item: PhotosPickerItem) async {
        let turn = inputTurn.next()
        let typed = text
        photo = nil
        error = nil
        readingPhoto = true
        defer { if inputTurn.isCurrent(turn) { readingPhoto = false } }
        do {
            let choice = try await InvitationPhoto.choose(from: item)
            guard inputTurn.isCurrent(turn), text == typed, !Task.isCancelled else { return }
            switch choice {
            case let .one(code):
                text = code
                editing = false
            case let .several(codes): photoChoices = codes
            case .none, .unrelated: error = InvitationPhoto.message(for: choice)
            }
        } catch is CancellationError {
            return
        } catch {
            guard inputTurn.isCurrent(turn), text == typed else { return }
            self.error = InvitationPhoto.message(for: error)
        }
    }
}

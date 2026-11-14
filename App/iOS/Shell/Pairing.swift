import CoreImage
import PhotosUI
import SwiftUI
import TrackexCore
import TrackexHubClient
import TrackexUI
import UIKit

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

    /// The text of the first QR code in an image.
    static func qrText(in imageData: Data) throws -> String {
        guard let image = CIImage(data: imageData),
              let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]),
              let text = detector.features(in: image).compactMap({ ($0 as? CIQRCodeFeature)?.messageString }).first
        else { throw Failure.noCode }
        return text
    }
}

/// Pairing by pasting the invitation or scanning its QR code from an image (a screenshot or photo).
struct PairingView: View {
    let model: AppModel
    let paired: () async -> Void
    @State private var text = ""
    @State private var photo: PhotosPickerItem?
    @State private var error: String?
    @State private var busy = false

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
                Text("Run `trackex-hub invite` on the hub, then paste the line it prints or pick a picture of its QR code.")
                    .font(TTType.bodyText)
                    .foregroundStyle(Color.textSecondary)
                    .multilineTextAlignment(.center)
                invitationField
                    .padding(.top, TTSpace.s)
                HStack(spacing: TTSpace.m) {
                    Button("Paste") { text = UIPasteboard.general.string ?? "" }
                    PhotosPicker(selection: $photo, matching: .images) {
                        Text("Scan").accessibilityLabel("Scan a QR code picture")
                    }
                }
                .buttonStyle(CapsuleButtonStyle(kind: .control, height: TTLayout.minimumTapTarget))
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(TTType.bodyText)
                        .foregroundStyle(Color.statusError)
                        .frame(maxWidth: .infinity, alignment: .leading)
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
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task { await scan(item) }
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

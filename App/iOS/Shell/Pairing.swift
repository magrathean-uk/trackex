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
        Form {
            Section {
                Text("Run `trackex-hub invite` on the hub, then paste the line it prints or pick a picture of its QR code.")
                    .foregroundStyle(.secondary)
            }
            Section("Invitation") {
                TextField("Invitation", text: $text, axis: .vertical)
                    .lineLimit(3...8)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Paste") { text = UIPasteboard.general.string ?? "" }
                PhotosPicker("Scan a QR code picture", selection: $photo, matching: .images)
            }
            if let error {
                Section { Text(error).foregroundStyle(Color.statusError) }
            }
            Section {
                Button(busy ? "Pairing" : "Pair") { pair() }.disabled(busy || text.isEmpty)
            }
        }
        .navigationTitle("Pair with your hub")
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task { await scan(item) }
        }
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

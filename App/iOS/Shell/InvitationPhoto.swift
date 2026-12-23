import CoreTransferable
import Foundation
import ImageIO
import PhotosUI
import SwiftUI
import TrackexCore
import TrackexHubClient
import UniformTypeIdentifiers

// Reading a picked photo for an invitation without holding the picture in memory or blocking the screen (#291):
// the photo is copied to a temporary file (not loaded as `Data`), its size is checked from the file and the
// image header, and the shrink and detection run off the main thread and stop when the pick is replaced.

/// A picked photo as a temporary file the reader deletes afterwards.
struct PickedPhotoFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("invitation-photo-\(UUID().uuidString)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedPhotoFile(url: copy)
        }
    }
}

enum InvitationPhoto {
    /// The invitation choice in a picked photo. Throws `InvitationInput.Failure` for what the person can fix,
    /// and `CancellationError` when the surrounding task was cancelled.
    static func choose(from item: PhotosPickerItem) async throws -> InvitationCandidates.Choice {
        guard let file = try await item.loadTransferable(type: PickedPhotoFile.self) else {
            throw InvitationInput.Failure.noCode
        }
        defer { try? FileManager.default.removeItem(at: file.url) }
        return try await choose(fromFileAt: file.url)
    }

    /// Checks the file's size before the image is opened, then reads off the main thread.
    static func choose(fromFileAt url: URL) async throws -> InvitationCandidates.Choice {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= InvitationInput.maxPhotoBytes else { throw InvitationInput.Failure.photoTooLarge }
        let work = Task.detached(priority: .userInitiated) { () throws -> [String] in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
            else { throw InvitationInput.Failure.noCode }
            return try InvitationInput.qrTexts(in: source)
        }
        let texts = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        return InvitationCandidates.choose(from: texts, accepts: InvitationInput.isInvitation)
    }

    /// The failure text for a photo that gave no single invitation (several are handled by the caller's choice).
    static func message(for choice: InvitationCandidates.Choice) -> String? {
        switch choice {
        case .none: InvitationInput.Failure.noCode.description
        case .unrelated: InvitationInput.Failure.noInvitation.description
        case .one, .several: nil
        }
    }

    /// What a failed read says: the person's fix for an input problem, a plain line for anything else.
    static func message(for error: any Error) -> String {
        (error as? InvitationInput.Failure)?.description ?? "That photo could not be read. Choose another or paste the invitation."
    }
}

/// The same review in first setup and in Pair Again: the host, the first half of the certificate fingerprint and how
/// long the invitation stays valid, in the system's group box. A long host and the fingerprint wrap.
struct InvitationReviewGroup: View {
    let invitation: HubInvitation

    var body: some View {
        let review = InvitationReview(invitation)
        TimelineView(.everyMinute) { context in
            let expired = review.validity(now: context.date).isExpired
            OnboardingFactGroup {
                OnboardingFactRow(symbol: "server.rack", title: review.summary.host, detail: "Host")
                OnboardingFactRow(symbol: "lock", title: review.summary.fingerprintPrefix, detail: "Certificate fingerprint")
                OnboardingFactRow(
                    symbol: expired ? "clock.badge.exclamationmark" : "clock", title: review.validityText(now: context.date),
                    detail: "Validity", tone: expired ? .bad : .accent)
            }
        }
        .accessibilityIdentifier("pairing.review")
    }
}

extension View {
    /// Two or more invitations in one photo: the person chooses by host and fingerprint, or takes a clearer photo.
    func invitationChoice(_ codes: Binding<[String]>, choose: @escaping (String) -> Void) -> some View {
        let shown = Binding(get: { !codes.wrappedValue.isEmpty }, set: { if !$0 { codes.wrappedValue = [] } })
        return confirmationDialog("More than one invitation", isPresented: shown, titleVisibility: .visible) {
            ForEach(codes.wrappedValue, id: \.self) { code in
                if let invitation = try? InvitationInput.parse(code, now: .distantPast) {
                    // Short enough for a button; the review after the choice shows the half to compare.
                    let prefix = InvitationSummary.fingerprintPrefix(of: invitation.tlsPin)
                    Button("\(InvitationSummary(invitation).host), \(prefix)") { choose(code) }
                }
            }
            Button("Choose a Clearer Photo", role: .cancel) {}
        } message: {
            Text("This photo shows more than one Trackex invitation. Choose the one for your hub.")
        }
    }
}

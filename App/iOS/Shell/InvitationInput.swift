import CoreImage
import Foundation
import ImageIO
import TrackexCore
import TrackexHubClient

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
        case noInvitation
        case severalInvitations
        case tooLong
        case photoTooLarge

        var description: String {
            switch self {
            case .empty: "Paste the invitation or scan its QR code."
            case .tooLong: "This is too long to be a Trackex invitation. Paste only the line your hub printed."
            case .photoTooLarge: "That picture is too large. Take a screenshot of the QR code and choose that."
            case .unreadable: "This is not a Trackex invitation. Paste the whole line your hub printed, or scan its QR code."
            case .expired: "This invitation has expired. Create a new one on your hub."
            case .noCode: "No QR code was found in that image. Choose a clearer photo or a screenshot, or paste the invitation."
            case .noInvitation: "That image has a QR code, but not a Trackex invitation. Choose the right photo or paste the invitation."
            case .severalInvitations: "That image has more than one Trackex invitation. Choose a clearer photo of one."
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

    /// The invitation's text in an image, by the one candidate rule (`InvitationCandidates`): a relevant code among
    /// unrelated ones is the one chosen; two relevant ones throw `severalInvitations`. The byte count and the pixel
    /// count (read from the image header, before any decoding) are checked first.
    static func qrText(in imageData: Data) throws -> String {
        try checkPhotoSize(imageData)
        guard let source = CGImageSourceCreateWithData(imageData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { throw Failure.noCode }
        switch InvitationCandidates.choose(from: try qrTexts(in: source), accepts: isInvitation) {
        case .none: throw Failure.noCode
        case .unrelated: throw Failure.noInvitation
        case let .one(text): return text
        case .several: throw Failure.severalInvitations
        }
    }

    /// The side the picture is shrunk to before detection: a QR code needs far fewer pixels than a camera gives,
    /// and the shrunk copy bounds the memory and the time whatever the original was.
    static let detectionSide = 2048

    /// Every QR code found in the image, in the order found. Checks the pixel count first and stops between steps
    /// if the surrounding task was cancelled. Synchronous: callers run it off the main thread.
    static func qrTexts(in source: CGImageSource) throws -> [String] {
        try checkPhotoSize(source)
        try Task.checkCancellation()
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: detectionSide,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw Failure.noCode }
        try Task.checkCancellation()
        guard let detector = CIDetector(
            ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        else { throw Failure.noCode }
        return detector.features(in: CIImage(cgImage: image)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }
}

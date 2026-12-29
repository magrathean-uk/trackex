import CoreImage
import Foundation
import ImageIO
import Observation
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

/// The current invitation input of one pairing screen. Retry Save and the photo's progress belong to the input
/// that started them: newer input (Back, an edit, a paste, a scan or a photo) retires both.
@MainActor @Observable final class PairingInput {
    private var turn = InvitationInputTurn()
    private var retryTurn: UInt64?
    private var photoRead: Task<Void, Never>?
    private(set) var isReadingPhoto = false

    /// The turn a pairing or a retry starts from; its outcome is for that input only.
    var current: UInt64 { turn.current }

    func isCurrent(_ started: UInt64) -> Bool { turn.isCurrent(started) }

    /// Only for the input whose grant could not be saved.
    var offersRetrySave: Bool { retryTurn == turn.current }

    /// Records how a pairing or retry ended; an outcome for replaced input changes nothing.
    func offerRetrySave(_ offered: Bool, for started: UInt64) {
        guard isCurrent(started) else { return }
        retryTurn = offered ? started : nil
    }

    /// Newer input: cancels the photo being read and clears its progress.
    func replace() {
        cancelPhoto()
        _ = turn.next()
    }

    func cancelPhoto() {
        photoRead?.cancel()
        photoRead = nil
        isReadingPhoto = false
    }

    /// Reads a photo as the newest input. The turn is taken before this returns, so input made before the read
    /// starts is still newer. `finished` is not called once the read is replaced or cancelled.
    @discardableResult
    func readPhoto(
        _ read: @escaping @MainActor () async throws -> InvitationCandidates.Choice,
        finished: @escaping @MainActor (Result<InvitationCandidates.Choice, any Error>) -> Void
    ) -> Task<Void, Never> {
        replace()
        isReadingPhoto = true
        let task = Task {
            let result: Result<InvitationCandidates.Choice, any Error>
            do {
                result = .success(try await read())
            } catch {
                result = .failure(error)
            }
            // Every replacement cancels this task, so a late result stops here and leaves newer progress alone.
            guard !Task.isCancelled else { return }
            isReadingPhoto = false
            if case let .failure(error) = result, error is CancellationError { return }
            finished(result)
        }
        photoRead = task
        return task
    }
}

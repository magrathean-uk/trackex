import Foundation
import ImageIO
import TrackexCore
import TrackexHubClient
import VisionKit

/// What Connect says when a pairing request failed. The transport reports a refused Local Network prompt as
/// `HubError.unreachable`, so for a hub on the local network the platform probe is asked: a denial gets the
/// Local Network words and an Open Settings button here, before any pairing exists, instead of on page 6.
struct PairingFailureAdvice: Equatable {
    let message: String
    let opensSettings: Bool

    static func resolve(_ error: any Error, hubHost: String?,
                        localNetworkDenied: LocalNetworkDenial) async -> PairingFailureAdvice {
        if case .unreachable? = error as? HubError, let hubHost, ConnectionTest.isLocalNetworkHost(hubHost),
           await localNetworkDenied() {
            return PairingFailureAdvice(
                message: ConnectionFailure.localNetworkDenied.message(hubIsLocal: true), opensSettings: true)
        }
        return PairingFailureAdvice(message: PairingMessage.text(for: error), opensSettings: false)
    }
}

extension InvitationInput {
    /// The byte count, then the pixel count read from the image header, before anything is decoded.
    static func checkPhotoSize(_ imageData: Data) throws {
        guard imageData.count <= maxPhotoBytes else { throw Failure.photoTooLarge }
        guard let source = CGImageSourceCreateWithData(imageData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { throw Failure.noCode }
        try checkPhotoSize(source)
    }

    /// The pixel count from the header; nothing is decoded.
    static func checkPhotoSize(_ source: CGImageSource) throws {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.int64Value,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.int64Value
        else { throw Failure.noCode }
        guard width > 0, height > 0, width * height <= Int64(maxPhotoPixels) else { throw Failure.photoTooLarge }
    }
}

/// Which piece of invitation input is the latest. Every paste, scan or photo takes a turn; a photo read that
/// finishes after a newer input checks its turn and is dropped, so it never replaces what came after it.
struct InvitationInputTurn: Equatable {
    private(set) var current: UInt64 = 0

    mutating func next() -> UInt64 {
        current &+= 1
        return current
    }

    func isCurrent(_ turn: UInt64) -> Bool { turn == current }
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
            "Couldn't save the pairing. Try again. If you restart Trackex, create a new invitation."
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

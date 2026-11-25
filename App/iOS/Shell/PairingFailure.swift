import Foundation
import ImageIO
import TrackexCore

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
        guard let source = CGImageSourceCreateWithData(imageData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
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

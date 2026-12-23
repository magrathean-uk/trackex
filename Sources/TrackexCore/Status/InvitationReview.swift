import Foundation

// What a person checks before pairing, the same in first setup and in Pair Again (#291): where the hub is, the
// first half of its certificate fingerprint and how long the invitation stays valid; and the one rule that picks an
// invitation out of the QR codes found in a photo. Pure, so each outcome is tested without a view.

/// The two facts a person compares with their hub before pairing: where it is and the first half of its certificate
/// fingerprint (the invitation's `tls_pin`, a SHA-256 in lowercase hex). Sixteen bytes cannot be matched on purpose;
/// four can, so the short form only tells invitations apart.
public struct InvitationSummary: Equatable, Sendable {
    public let host: String
    public let fingerprintPrefix: String

    public init(_ invitation: HubInvitation) {
        self.init(hubURL: invitation.hubURL, tlsPin: invitation.tlsPin)
    }

    public init(hubURL: URL, tlsPin: String) {
        var host = hubURL.host(percentEncoded: false) ?? hubURL.absoluteString
        if host.contains(":") { host = "[\(host)]" }
        if let port = hubURL.port { host += ":\(port)" }
        self.host = host
        fingerprintPrefix = Self.fingerprintPrefix(of: tlsPin, bytes: 16)
    }

    /// The first bytes, four unless said otherwise, as upper-case pairs, then an ellipsis character after them.
    public static func fingerprintPrefix(of pin: String, bytes: Int = 4) -> String {
        let digits = Array(pin.uppercased())
        let pairs = stride(from: 0, to: min(digits.count, bytes * 2), by: 2).map { start in
            String(digits[start..<min(start + 2, digits.count)])
        }
        return pairs.joined(separator: " ") + " \u{2026}"
    }
}

/// An invitation as the review shows it: the summary and how long it has left.
public struct InvitationReview: Equatable, Sendable {
    public let summary: InvitationSummary
    public let expiresAt: Date

    public init(_ invitation: HubInvitation) {
        summary = InvitationSummary(invitation)
        expiresAt = invitation.expiresAt
    }

    public enum Validity: Equatable, Sendable {
        case valid(minutesLeft: Int)
        case expired

        public var isExpired: Bool { self == .expired }
    }

    /// Whole minutes left, rounded down; zero means under a minute.
    public func validity(now: Date) -> Validity {
        let seconds = expiresAt.timeIntervalSince(now)
        guard seconds > 0 else { return .expired }
        return .valid(minutesLeft: Int(seconds / 60))
    }

    public func validityText(now: Date) -> String {
        switch validity(now: now) {
        case .expired:
            return "Expired. Create a new invitation on your hub."
        case let .valid(minutes) where minutes < 1:
            return "Valid for less than a minute"
        case let .valid(minutes) where minutes < 120:
            return "Valid for \(minutes) more \(minutes == 1 ? "minute" : "minutes")"
        case let .valid(minutes):
            return "Valid for \(minutes / 60) more hours"
        }
    }
}

/// Which of the QR codes found in one picture is the invitation. One rule for every route that reads a picture,
/// the same as the live scanner's filter: only a code that is an invitation counts, whatever else is in view.
public enum InvitationCandidates {
    public enum Choice: Equatable, Sendable {
        /// No QR code in the picture.
        case none
        /// Codes were found and none of them is an invitation.
        case unrelated(count: Int)
        /// Exactly one distinct invitation.
        case one(String)
        /// Two or more distinct invitations: the person chooses, or takes a clearer photo.
        case several([String])
    }

    /// `texts` in the order found. The same text read twice counts once.
    public static func choose(from texts: [String], accepts: (String) -> Bool) -> Choice {
        guard !texts.isEmpty else { return .none }
        var seen = Set<String>()
        var relevant: [String] = []
        for text in texts {
            let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard accepts(text), seen.insert(key).inserted else { continue }
            relevant.append(text)
        }
        switch relevant.count {
        case 0: return .unrelated(count: texts.count)
        case 1: return .one(relevant[0])
        default: return .several(relevant)
        }
    }
}

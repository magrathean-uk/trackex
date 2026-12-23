import Foundation

/// The pairing window's state, apart from AppKit: which code is current, when it ends, and what a poll of the
/// paired-device count may say. Every asynchronous result carries the generation it was started for, and a result
/// for any other generation is dropped, so a slow answer never touches a replacement code, an expired one or a
/// closed window.
struct PairingFlow: Equatable {
    enum Phase: Equatable {
        case idle
        /// A code was asked for and has not come back.
        case creating
        case showing(expiresAt: Date)
        case expired
        case failed(String)
    }

    private(set) var phase = Phase.idle
    private(set) var generation = 0
    /// The count the first successful poll for this code saw; a rise above it is what the window reports.
    private(set) var baseline: Int?
    private(set) var pollInFlight = false
    private(set) var countRose = false
    private var ticks = 0

    /// Polls happen every this many one-second ticks.
    static let pollEvery = 3

    /// The invitation's code can be shown to the owner: it is current and has not ended.
    var isShowing: Bool {
        if case .showing = phase { return true }
        return false
    }

    /// The hub may hold an unused code that this window asked for. New Code and closing the window cancel it
    /// there, because it would otherwise pair any phone until it expires.
    var holdsCode: Bool {
        switch phase {
        case .creating, .showing: true
        case .idle, .expired, .failed: false
        }
    }

    /// A code is requested (the window opened, or New Code): everything started for an earlier one is stale.
    mutating func beginCode() -> Int {
        generation += 1
        phase = .creating
        baseline = nil
        pollInFlight = false
        countRose = false
        ticks = 0
        return generation
    }

    /// The code arrived. False when it is for a superseded request.
    mutating func codeCreated(generation requested: Int, expiresAt: Date) -> Bool {
        guard requested == generation, phase == .creating else { return false }
        phase = .showing(expiresAt: expiresAt)
        return true
    }

    mutating func codeFailed(generation requested: Int, message: String) -> Bool {
        guard requested == generation, phase == .creating else { return false }
        phase = .failed(message)
        return true
    }

    /// The window closed or was dismissed: nothing started earlier may land.
    mutating func close() {
        generation += 1
        phase = .idle
        baseline = nil
        pollInFlight = false
        countRose = false
        ticks = 0
    }

    enum Tick: Equatable {
        case nothing
        case countdown(seconds: Int)
        case expired
    }

    /// One second passed. The code ends at its expiry; the generation moves on so a poll still running is dropped.
    mutating func tick(now: Date) -> Tick {
        guard case .showing(let expiresAt) = phase else { return .nothing }
        let left = Int(expiresAt.timeIntervalSince(now).rounded(.down))
        guard left > 0 else {
            generation += 1
            phase = .expired
            pollInFlight = false
            return .expired
        }
        ticks += 1
        return .countdown(seconds: left)
    }

    /// The generation to poll for, when one is due: a code is showing, none is outstanding and the interval passed.
    mutating func pollIfDue() -> Int? {
        guard isShowing, !pollInFlight, ticks > 0, ticks % Self.pollEvery == 0 else { return nil }
        pollInFlight = true
        return generation
    }

    /// A poll answered. Returns true when the window should now say the count rose. A missing count, an unchanged
    /// one or one from another generation says nothing; the count alone never names this code's pairing.
    mutating func pollFinished(generation polled: Int, devices: Int?) -> Bool {
        guard polled == generation else { return false }
        pollInFlight = false
        guard isShowing, let devices else { return false }
        guard let baseline else {
            self.baseline = devices
            return false
        }
        if devices < baseline {
            self.baseline = devices
            return false
        }
        guard devices > baseline, !countRose else { return false }
        countRose = true
        return true
    }

    static let countRoseNote = "A device was added to the hub. If your phone says it is paired, choose Done."
    static let guidance = "Check the phone: when Trackex says it is paired, choose Done."

    static let oldCodeNote = "The previous code could not be cancelled. It works until it expires."

    /// The whole certificate fingerprint in the upper-case pairs that the phone shows before it pairs, so the
    /// two can be compared: two rows of 16 bytes for a SHA-256.
    static func fingerprint(_ pin: String) -> String {
        let digits = Array(pin.uppercased())
        let pairs = stride(from: 0, to: digits.count, by: 2).map { String(digits[$0..<min($0 + 2, digits.count)]) }
        return stride(from: 0, to: pairs.count, by: 16)
            .map { pairs[$0..<min($0 + 16, pairs.count)].joined(separator: " ") }
            .joined(separator: "\n")
    }

    /// The countdown line.
    static func countdownText(seconds: Int) -> String {
        String(format: "Single use. Expires in %d:%02d", seconds / 60, seconds % 60)
    }
}

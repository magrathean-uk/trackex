import Foundation
import Network
import Observation
import TrackexCore
import TrackexUI

/// The three visible checks of the connection test, in the order they are shown.
enum ConnectionCheck: Int, CaseIterable, Sendable {
    case reachable, accepted, readable

    /// The row title once the check has passed.
    var passedTitle: String {
        switch self {
        case .reachable: "Hub reachable \u{00B7} fingerprint matches"
        case .accepted: "Pairing accepted"
        case .readable: "History readable"
        }
    }

    /// The row title while the check is waiting, running or failed (the mock-up drops the fingerprint clause).
    var title: String {
        switch self {
        case .reachable: "Hub reachable"
        case .accepted: "Pairing accepted"
        case .readable: "History readable"
        }
    }
}

/// Why the first failing check failed. The mapping from `HubError` is `ConnectionTest.classify`.
enum ConnectionFailure: Equatable, Sendable {
    /// No reply: the hub is asleep, off, or this iPhone cannot reach its network.
    case hubUnreachable
    /// iOS refused Local Network access; looks like `hubUnreachable` to the transport.
    case localNetworkDenied
    /// The hub showed another certificate than the one confirmed when pairing.
    case pinMismatch
    /// 401, or no pairing on this phone: expired or revoked.
    case pairingRejected
    /// The hub answered but the history reply was refused, failed or unreadable.
    case historyUnreadable
    /// The read failed on this iPhone, so nothing is known about the hub.
    case notCompleted

    /// The check this failure belongs to.
    var check: ConnectionCheck {
        switch self {
        case .hubUnreachable, .localNetworkDenied, .pinMismatch: .reachable
        case .pairingRejected: .accepted
        case .historyUnreadable, .notCompleted: .readable
        }
    }

    /// The detail line on the failed row.
    var detail: String {
        switch self {
        case .hubUnreachable: "No response from hub"
        case .localNetworkDenied: "Local Network access denied"
        case .pinMismatch: "Fingerprint mismatch"
        case .pairingRejected: "Pairing expired or revoked"
        case .historyUnreadable, .notCompleted: "History read failed"
        }
    }

    var title: String {
        switch self {
        case .hubUnreachable: "Hub unreachable"
        case .localNetworkDenied: "Local Network is off"
        case .pinMismatch: "Certificate changed"
        case .pairingRejected: "Pairing was rejected"
        case .historyUnreadable: "History unavailable"
        case .notCompleted: "Test not completed"
        }
    }

    /// The page's hero symbol (SF Symbols) for this failure.
    var symbol: String {
        switch self {
        case .hubUnreachable, .localNetworkDenied: "wifi.slash"
        case .pinMismatch: "lock.fill"
        case .pairingRejected, .historyUnreadable, .notCompleted: "exclamationmark.triangle.fill"
        }
    }

    /// `hubIsLocal`: the hub is on the local network, where a declined Local Network prompt also looks like a
    /// silent hub, so the fallback hint is added when the probe could not say.
    func message(hubIsLocal: Bool) -> String {
        switch self {
        case .hubUnreachable:
            let base = "Check that the hub is awake and this iPhone can reach its network."
            return hubIsLocal ? base + " If you declined Local Network access, allow Trackex in Settings." : base
        case .localNetworkDenied: return "Allow Trackex in Settings > Privacy & Security > Local Network, then try again."
        case .pinMismatch: return "The fingerprint differs from the one you confirmed."
        case .pairingRejected: return "Create a new invitation on your hub."
        case .historyUnreadable: return "The hub responded but could not open your history."
        case .notCompleted: return "This iPhone could not complete the test."
        }
    }

    /// Certificate mismatch and a lost pairing cannot be fixed by trying again: the only action is a new pairing.
    var needsNewPairing: Bool { self == .pinMismatch || self == .pairingRejected }
}

enum ConnectionCheckState: Equatable, Sendable {
    case pending
    case running
    case passed
    /// An earlier check the failure says nothing about: no tick without evidence.
    case notChecked
    case failed(ConnectionFailure)
}

extension ConnectionTest.Phase {
    /// The shared lifecycle word the page headings use (`ConnectionHeading`).
    var run: CheckRunPhase {
        switch self {
        case .idle: .idle
        case .running: .running
        case .passed: .passed
        case .failed: .failed
        }
    }
}

/// Whether iOS has refused this app Local Network access. A seam: the real probe is `LocalNetworkProbe`.
typealias LocalNetworkDenial = @Sendable () async -> Bool

/// The connection test of first run (page 6) and of Settings > Hub > "Test connection". One authenticated
/// `days()` read over the pinned session proves all three checks; the answer is shown in order, one check at a
/// time, and stops at the first failure (later rows stay "Waiting"); an earlier check the reply did not prove is "Not checked".
/// A hub with managed recovery refuses a read bound to no position, so that read is made again at its position.
///
/// - reachable with matching pin: the transport got a reply (no `unreachable`, no `pinMismatch`);
/// - pairing accepted: the reply was not a 401 and a pairing exists;
/// - history readable: the reply was a valid days page.
///
/// A transient error (no reply, a 5xx) is tried once more after `retryDelay` before it is reported.
///
/// Local Network: the transport collapses every connection failure into `HubError.unreachable`, so a refused
/// prompt cannot be told from a sleeping hub by the error alone. When the hub is on the local network and the
/// read ends unreachable, `localNetworkDenied` (the platform probe, below) is asked; only a positive answer
/// gives the Local Network message. Otherwise the generic message gains a hint about the setting.
@MainActor
@Observable
final class ConnectionTest {
    /// How many reads are made for a transient error, and the wait between them.
    struct Retry: Sendable {
        var attempts = 2
        var delay: Duration = .milliseconds(1500)
    }

    private(set) var states: [ConnectionCheckState] = Array(repeating: .pending, count: ConnectionCheck.allCases.count)
    /// The hub's host once known (the connection test page's message).
    private(set) var hubHost: String?
    private(set) var hubIsLocal = false

    @ObservationIgnored private let hub: any HubAPI
    @ObservationIgnored private let localNetworkDenied: LocalNetworkDenial
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let pace: Duration
    @ObservationIgnored private let retry: Retry
    @ObservationIgnored private let today: @Sendable () -> LocalDay
    @ObservationIgnored private var generation = 0

    init(hub: any HubAPI, retry: Retry = Retry(), pace: Duration = MagraDuration.confirmation,
         localNetworkDenied: @escaping LocalNetworkDenial = { await LocalNetworkProbe.isDenied() },
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         today: @escaping @Sendable () -> LocalDay = { ConnectionTest.localToday() }) {
        self.hub = hub
        self.retry = retry
        self.pace = pace
        self.localNetworkDenied = localNetworkDenied
        self.sleep = sleep
        self.today = today
    }

    // MARK: State

    enum Phase: Equatable {
        case idle, running, passed
        case failed(ConnectionFailure)
    }

    var phase: Phase {
        if let failure = failure { return .failed(failure) }
        if states.allSatisfy({ $0 == .passed }) { return .passed }
        if states.contains(.running) { return .running }
        return .idle
    }

    var failure: ConnectionFailure? {
        for case let .failed(failure) in states { return failure }
        return nil
    }

    // MARK: Run

    /// Runs the three checks from the start. A newer run (Try again) supersedes an older one; cancelling the
    /// calling task puts the checks back to waiting.
    func run() async {
        generation += 1
        let mine = generation
        states = [.running, .pending, .pending]
        var pairingKnown = false
        if case let .paired(credential) = await hub.pairingState() {
            pairingKnown = true
            guard mine == generation else { return }
            hubHost = credential.hubURL.host()
            hubIsLocal = hubHost.map(Self.isLocalNetworkHost) ?? false
        }
        let error = await read()
        guard !Task.isCancelled else {
            if mine == generation { states = Array(repeating: .pending, count: states.count) }
            return
        }
        var failure = error.map(Self.classify)
        if failure == .hubUnreachable, hubIsLocal {
            let denied = await localNetworkDenied()
            guard mine == generation, !Task.isCancelled else {
                if mine == generation { states = Array(repeating: .pending, count: states.count) }
                return
            }
            if denied { failure = .localNetworkDenied }
        }
        guard mine == generation else { return }
        let unproven = error.map { Self.unproven(by: $0, pairingKnown: pairingKnown) } ?? []
        await reveal(failure, unproven: unproven, generation: mine)
    }

    /// Shows the checks before the failure one at a time, passed or not checked, then the failure.
    private func reveal(_ failure: ConnectionFailure?, unproven: [ConnectionCheck], generation mine: Int) async {
        let passedCount = failure?.check.rawValue ?? states.count
        for index in 0..<passedCount {
            states[index] = unproven.contains { $0.rawValue == index } ? .notChecked : .passed
            if index + 1 < states.count { states[index + 1] = .running }
            if index + 1 < states.count || failure != nil {
                try? await sleep(pace)
                guard mine == generation, !Task.isCancelled else {
                    // Stopped mid-reveal: no check keeps a result the stopped run was still showing (#162).
                    if mine == generation { states = Array(repeating: .pending, count: states.count) }
                    return
                }
            }
        }
        if let failure { states[failure.check.rawValue] = .failed(failure) }
    }

    /// The days read, with one more try for a transient error. Nil on success.
    private func read() async -> (any Error)? {
        var last: (any Error)?
        for attempt in 1...max(1, retry.attempts) {
            do {
                let day = today()
                try await readDay(day)
                return nil
            } catch {
                last = error
                guard Self.isTransient(error), attempt < retry.attempts else { break }
                do { try await sleep(retry.delay) } catch { break }
            }
        }
        return last
    }

    /// One days read; refused for want of a recovery position, it is made again at the hub's current one.
    private func readDay(_ day: LocalDay) async throws {
        let hub = hub
        do {
            _ = try await hub.days(from: day, to: day, cursor: nil, ifNoneMatch: nil)
        } catch let refused as HubError where refused.holdsRecoveredHistory {
            guard case let .managed(position) = try await hub.historyStatus() else { throw refused }
            _ = try await HubRecoveryRead.$position.withValue(position) {
                try await hub.days(from: day, to: day, cursor: nil, ifNoneMatch: nil)
            }
        }
    }

    // MARK: Pure mapping

    /// No reply or a 5xx: worth one more try. Everything else is an answer.
    nonisolated static func isTransient(_ error: any Error) -> Bool {
        switch error as? HubError {
        case .unreachable?, .server?: true
        default: false
        }
    }

    /// The failure a read error stands for. A 401 (or no pairing at all) is a lost pairing; any other refusal,
    /// 5xx or unreadable reply is a failed history read. An error that is not the hub client's says nothing about the hub.
    nonisolated static func classify(_ error: any Error) -> ConnectionFailure {
        switch error as? HubError {
        case nil: .notCompleted
        case .pinMismatch?: .pinMismatch
        case .unreachable?: .hubUnreachable
        case .unauthorized?, .notPaired?: .pairingRejected
        case let .rejected(status, _, _)? where status == 401: .pairingRejected
        default: .historyUnreadable
        }
    }

    /// The checks before the failure that `error` does not prove. A phone without a working pairing refuses the read
    /// itself, before contacting the hub; a 5xx may come before the hub looked at the pairing.
    nonisolated static func unproven(by error: any Error, pairingKnown: Bool) -> [ConnectionCheck] {
        switch error as? HubError {
        case nil: [.reachable, .accepted]
        case .notPaired?: [.reachable]
        case .server?: [.accepted]
        default: classify(error) == .pairingRejected && !pairingKnown ? [.reachable] : []
        }
    }

    /// True for hosts that live on the local network, where iOS asks for Local Network access: private IPv4
    /// ranges, link-local, `.local` names, single-label names and private IPv6 prefixes. A tunnel address
    /// (such as 10.x on WireGuard) is indistinguishable from LAN here, which only costs one cheap probe.
    nonisolated static func isLocalNetworkHost(_ host: String) -> Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if name.hasSuffix(".local") || name.hasSuffix(".lan") || name.hasSuffix(".home.arpa") { return true }
        if name.contains(":") { return name.hasPrefix("fe80:") || name.hasPrefix("fc") || name.hasPrefix("fd") }
        let octets = name.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        if octets.count == 4, octets.allSatisfy({ $0 != nil && (0...255).contains($0!) }) {
            let first = octets[0]!, second = octets[1]!
            return first == 10 || (first == 172 && (16...31).contains(second)) || (first == 192 && second == 168)
                || (first == 169 && second == 254)
        }
        return !name.contains(".")
    }

    nonisolated static func localToday() -> LocalDay {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return LocalDay(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1)
            ?? LocalDay(year: 1970, month: 1, day: 1)!
    }
}

/// Settings' "Test connection": the check on screen, and each press's one run. The page takes the run before it
/// starts it, so a page that comes back does not run it again.
struct ConnectionTestRequest {
    private(set) var test: ConnectionTest?
    private(set) var presses = 0
    private var taken = 0

    mutating func press(_ test: ConnectionTest) {
        self.test = test
        presses += 1
    }

    /// The check still to be run; nil once taken, and after `clear()`.
    mutating func take() -> ConnectionTest? {
        guard presses > taken else { return nil }
        taken = presses
        return test
    }

    mutating func clear() {
        test = nil
        taken = presses
    }
}

/// Asks the platform whether Local Network access was refused: a Bonjour browse for a service type of ours.
/// A refusal makes the browser wait with `kDNSServiceErr_PolicyDenied` (-65570); a missing `NSBonjourServices`
/// entry reports `kDNSServiceErr_NoAuth` (-65555) instead, which counts as "not denied". Needs
/// `_trackex-probe._tcp` in `NSBonjourServices` (Info.plist, B6.5); without it the probe never reports a denial
/// and the generic "hub unreachable" message carries the Local Network hint. Unproven off a device. The browse
/// runs only when the hub could not be reached, and `NSLocalNetworkUsageDescription` says so (App Review).
enum LocalNetworkProbe {
    static let serviceType = "_trackex-probe._tcp"
    private static let policyDenied: Int32 = -65570

    static func isDenied(timeout: Duration = .seconds(2)) async -> Bool {
        let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: .tcp)
        let (verdicts, sender) = AsyncStream<Bool>.makeStream()
        browser.stateUpdateHandler = { state in
            switch state {
            case let .waiting(error):
                if case let .dns(code) = error, code == policyDenied { sender.yield(true) }
                sender.finish()
            case .failed, .cancelled:
                sender.finish()
            default:
                break
            }
        }
        browser.start(queue: .global(qos: .userInitiated))
        defer { browser.cancel() }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await denied in verdicts { return denied }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}

extension ConnectionCheckState {
    /// One word or phrase for the state, as a Settings row value and a first-run detail line.
    var summary: String {
        switch self {
        case .pending: "Waiting"
        case .running: "Checking"
        case .passed: "Passed"
        case .notChecked: "Not checked"
        case let .failed(failure): failure.detail
        }
    }
}

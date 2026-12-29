import Foundation
import Network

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

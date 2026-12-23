import Foundation

/// What launchd knows about the hub's loaded job. An open port alone cannot tell a hub that keeps failing to
/// start from one that runs, because another program may hold the port.
struct HubJob: Equatable {
    var hasProcess: Bool
    var lastRunFailed: Bool

    /// Reads the text of `launchctl print <service>`. Apple does not promise its form, so a line that is missing
    /// or reads differently is never taken as a failure.
    init(launchctlPrint text: String) {
        hasProcess = false
        lastRunFailed = false
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "pid": hasProcess = Int(parts[1]) != nil
            // "0", "1", "78: EX_CONFIG" or "(never exited)".
            case "last exit code": lastRunFailed = lastRunFailed || (Int(parts[1].prefix { $0.isNumber }) ?? 0) != 0
            case "last terminating signal": lastRunFailed = true
            default: break
            }
        }
    }

    /// The hub ended with an error and launchd has not started it again yet (it waits up to 30 seconds).
    var isFailing: Bool { !hasProcess && lastRunFailed }
}

/// The hub's log, read from its end.
enum HubLog {
    /// How much of the end is enough for the last line.
    static let tailBytes: UInt64 = 8192

    /// The last line that says something. `tail` may begin in the middle of a line or of a character.
    static func lastLine(of tail: Data) -> String? {
        for bytes in tail.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let text = String(bytes: bytes, encoding: .utf8) else { continue }
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { return line }
        }
        return nil
    }
}

/// How a hub that was just started is doing. Its first start makes the certificate and the database that a pairing
/// code needs, so set-up waits for its answer, as `trackex-hub setup` does.
enum HubStart: Equatable {
    case ready
    case waiting
    case failed(String)

    /// The same limit as `trackex-hub setup`.
    static let limit: TimeInterval = 90

    static func judge(_ snapshot: HubSnapshot, waited: TimeInterval) -> HubStart {
        if snapshot.readiness == .answering { return .ready }
        if snapshot.failing {
            let reason = snapshot.lastLogLine.map { "The last line of its log:\n\n\($0)" } ?? "Open Hub Log in the menu may say why."
            return .failed("The hub stopped with an error. macOS keeps trying to start it; once the menu says "
                + "\"\(HubMenuPlan.answeringTitle)\", choose Pair a Phone. \(reason)")
        }
        guard waited < limit else {
            return .failed("The hub did not answer within \(Int(limit)) seconds. Open Hub Log in the menu shows how far it got.")
        }
        return .waiting
    }
}

extension HubMenuPlan {
    /// What an action that is under way leaves of the menu: it is named in the first line, nothing that changes the
    /// hub can be chosen beside it, and Quit says that it waits.
    func whileWorking(_ title: String?) -> HubMenuPlan {
        guard let title else { return self }
        var entries = self.entries.filter { $0.id != .pairNote }
        if !entries.isEmpty { entries[0].title = title }
        for index in entries.indices {
            switch entries[index].id {
            case .pair, .setUp, .startOrStop, .keepAwake, .removeService, .deleteData:
                entries[index].enabled = false
            case .quitNote:
                entries[index].title = "Quit closes this menu only, once this is done."
            default:
                break
            }
        }
        return HubMenuPlan(entries: entries)
    }
}

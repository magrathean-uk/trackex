import Foundation
import TrackexCore

/// TrackexE2E drives the real phone store, outbox and hub client against a hub.
///
///   TrackexE2E upload --hub <trackex-hub> --work <dir> [--deletions]
///   TrackexE2E seed-day --hub <trackex-hub> --config <hub.toml> --work <dir>
///   TrackexE2E day-check <YYYY-MM-DD> --zones <file>   (TRACKEX_HUB_URL, TRACKEX_HUB_PIN, TRACKEX_HUB_BEARER)
///   TrackexE2E replay-days --pages <file>                     (offline, for tools/e2e/tests)
///   TrackexE2E replay-verdict --zones <file> --input <file>   (offline, for tools/e2e/tests)
///
/// `TRACKEX_E2E_FAULT` seeds one wrong hub state before the checks, so tests can prove a check fails.
/// Exit status: 0 pass, 1 a check failed, 2 usage.
let usage = """
    usage: TrackexE2E upload --hub <trackex-hub> --work <dir> [--deletions]
           TrackexE2E seed-day --hub <trackex-hub> --config <hub.toml> --work <dir>
           TrackexE2E day-check <YYYY-MM-DD> --zones <file>
           TrackexE2E replay-days --pages <file>
           TrackexE2E replay-verdict --zones <file> --input <file>
    """

/// `--name value` pairs and bare flags. An unknown or repeated option and an empty value are usage errors.
func options(_ args: ArraySlice<String>, allowed: Set<String>, flags: Set<String> = []) throws
    -> (values: [String: String], set: Set<String>) {
    var values: [String: String] = [:]
    var set: Set<String> = []
    var rest = args
    while let arg = rest.popFirst() {
        if flags.contains(arg) {
            guard set.insert(arg).inserted else { throw UsageError("\(arg) is given twice") }
        } else if allowed.contains(arg) {
            guard let value = rest.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
                throw UsageError("\(arg) needs a value")
            }
            guard values.updateValue(value, forKey: arg) == nil else { throw UsageError("\(arg) is given twice") }
        } else {
            throw UsageError("unexpected argument \(arg)")
        }
    }
    return (values, set)
}

func required(_ values: [String: String], _ key: String) throws -> URL {
    guard let value = values[key] else { throw UsageError("\(key) is required") }
    return URL(fileURLWithPath: value)
}

func main() async -> Int32 {
    let args = CommandLine.arguments.dropFirst()
    let environment = ProcessInfo.processInfo.environment
    let fault = environment["TRACKEX_E2E_FAULT"]
    do {
        switch args.first {
        case "upload":
            let parsed = try options(args.dropFirst(), allowed: ["--hub", "--work"], flags: ["--deletions"])
            let hub = try required(parsed.values, "--hub")
            let work = try required(parsed.values, "--work")
            if parsed.set.contains("--deletions") {
                try await deletionScenario(hubBinary: hub, work: work, fault: fault)
            } else {
                try await uploadScenario(hubBinary: hub, work: work, fault: fault)
            }
        case "seed-day":
            let parsed = try options(args.dropFirst(), allowed: ["--hub", "--config", "--work"])
            try await seedDay(hubBinary: required(parsed.values, "--hub"),
                              config: required(parsed.values, "--config"),
                              work: required(parsed.values, "--work"))
        case "day-check":
            guard let text = args.dropFirst().first, let day = LocalDay(text) else {
                throw UsageError("day-check needs a date YYYY-MM-DD")
            }
            let parsed = try options(args.dropFirst(2), allowed: ["--zones"])
            try await dayCheck(day: day, zonesFile: required(parsed.values, "--zones"), environment: environment)
        case "replay-days":
            let parsed = try options(args.dropFirst(), allowed: ["--pages"])
            try await replayDays(required(parsed.values, "--pages"))
        case "replay-verdict":
            let parsed = try options(args.dropFirst(), allowed: ["--zones", "--input"])
            try replayVerdict(zonesFile: required(parsed.values, "--zones"), input: required(parsed.values, "--input"))
        default:
            throw UsageError("unknown command")
        }
        return 0
    } catch let error as UsageError {
        FileHandle.standardError.write(Data("\(error)\n\(usage)\n".utf8))
        return 2
    } catch {
        FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
        return 1
    }
}

exit(await main())

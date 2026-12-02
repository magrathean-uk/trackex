import Foundation

/// Launch arguments the UI tests pass to reach states the seeded hub and simulator cannot produce. Debug
/// builds only: a release build always returns nil. The UI test target cannot import app code, so each
/// literal is repeated there.
enum UITestArguments {
    /// `-trackexUITestTracking paused` shows a confirmed runtime stop; `zoneSleep` a healthy zone sleep.
    static let tracking = "-trackexUITestTracking"
    static let reduceMotion = "-trackexUITestReduceMotion"
    static let locationRequest = "-trackexUITestLocationRequest"

    static var reducesMotion: Bool { value(of: reduceMotion) == "on" }

    static func value(of argument: String, in arguments: [String] = ProcessInfo.processInfo.arguments) -> String? {
        #if DEBUG
        guard let index = arguments.firstIndex(of: argument), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
        #else
        return nil
        #endif
    }
}

import Foundation

/// Whether this install offers the pilot Diagnostics (item 6): the Settings row, the five-tap Build alias, its
/// accessibility action and route on the iPhone, and the long press on the watch. Compiled into both apps
/// (App/iOS/Shell/DiagnosticsAccess.swift is a link to this file).
///
/// Device installs are Release builds too, so `DEBUG` alone would take the tool away from a development or ad
/// hoc install. Only a Debug build or an install that carries a provisioning profile (Xcode, development and
/// ad hoc installs do) shows it. TestFlight and App Store installs carry none, so App Review never meets
/// "Stop and exit" or "Exit in Background" (review 9 Dec, F3). The receipt file's name is not read: it was an
/// unconfirmed heuristic, and a missing receipt (the watch) passed it.
enum DiagnosticsAccess {
    static let isAvailable: Bool = {
        #if DEBUG
            let debug = true
        #else
            let debug = false
        #endif
        return isAvailable(
            debug: debug,
            hasProvisioningProfile: Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") != nil)
    }()

    /// The rule, apart from the bundle it reads.
    static func isAvailable(debug: Bool, hasProvisioningProfile: Bool) -> Bool {
        debug || hasProvisioningProfile
    }
}

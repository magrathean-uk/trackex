import Foundation

/// Whether this install offers the pilot Diagnostics (item 6): the Settings row, the five-tap Build alias, its
/// accessibility action and route on the iPhone, and the long press on the watch. Compiled into both apps
/// (App/iOS/Shell/DiagnosticsAccess.swift is a link to this file).
///
/// Device installs and TestFlight archives are Release builds too, so `DEBUG` alone would take the tool away
/// from the pilot. Only an App Store production install hides it: it carries no provisioning profile (Xcode,
/// development and ad hoc installs do) and its receipt is named "receipt" (TestFlight's is "sandboxReceipt").
/// The receipt name is a heuristic, to be confirmed on a TestFlight and an App Store install.
enum DiagnosticsAccess {
    static let isAvailable: Bool = {
        #if DEBUG
            let debug = true
        #else
            let debug = false
        #endif
        let bundle = Bundle.main
        return isAvailable(
            debug: debug,
            hasProvisioningProfile: bundle.url(forResource: "embedded", withExtension: "mobileprovision") != nil,
            receiptName: (bundle as any ReceiptLocating).appStoreReceiptURL?.lastPathComponent)
    }()

    /// The rule, apart from the bundle it reads.
    static func isAvailable(debug: Bool, hasProvisioningProfile: Bool, receiptName: String?) -> Bool {
        debug || hasProvisioningProfile || receiptName != "receipt"
    }
}

/// Reads the receipt location through a protocol, so the deprecation of `appStoreReceiptURL` (its successor,
/// `AppTransaction`, is asynchronous) does not warn at every build. Only the file name is read.
private protocol ReceiptLocating {
    var appStoreReceiptURL: URL? { get }
}

extension Bundle: ReceiptLocating {}

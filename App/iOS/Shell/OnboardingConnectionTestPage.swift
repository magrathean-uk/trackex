import SwiftUI
import TrackexCore
import TrackexUI

/// Page 6: test the new pairing (docs/design/DESIGN.md, "First run"; 06-test, network, offline, rejected, read
/// and pin mock-ups). Three checks run in order through `ConnectionTest` and stop at the first failure. The
/// primary action is Continue once all pass, Try again for a transient or Local Network failure, and "Back to
/// pairing" where only a new pairing helps (`onBackToPairing` returns to Connect; the saved pairing stays until
/// a new one replaces it). A certificate mismatch also hides the flow's Back, so the pairing cannot be walked
/// past, and offers Try again as well, for a mismatch that passes (a proxy or a captive portal).
struct OnboardingConnectionTestPage: View {
    let model: AppModel
    let onContinue: @MainActor () async -> Void
    let onBackToPairing: @MainActor () async -> Void
    @State private var test: ConnectionTest

    init(model: AppModel, onContinue: @escaping @MainActor () async -> Void,
         onBackToPairing: @escaping @MainActor () async -> Void) {
        self.model = model
        self.onContinue = onContinue
        self.onBackToPairing = onBackToPairing
        _test = State(initialValue: ConnectionTest(hub: model.services.hub))
    }

    var body: some View {
        OnboardingPage(
            symbol: symbol, title: title, message: message, primary: primary, secondary: secondary, back: back
        ) {
            OnboardingFactGroup {
                ForEach(ConnectionCheck.allCases, id: \.rawValue) { check in
                    ConnectionCheckRow(check: check, state: test.states[check.rawValue])
                }
            }
        }
        .task {
            // Not again once a result is showing (the page can reappear after a sheet or a background trip).
            if test.phase == .idle { await test.run() }
        }
    }

    private var host: String { test.hubHost ?? "your hub" }

    private var symbol: String { test.failure?.symbol ?? "checkmark.circle.fill" }

    private var title: String { test.failure?.title ?? "Connection test" }

    private var message: String {
        if let failure = test.failure { return failure.message(hubIsLocal: test.hubIsLocal) }
        return test.phase == .passed ? "Your iPhone can read history from \(host)." : "Checking your connection to \(host)."
    }

    private var primary: OnboardingAction? {
        switch test.phase {
        case .idle, .running:
            nil
        case .passed:
            OnboardingAction("Continue", perform: onContinue)
        case let .failed(failure):
            if failure.needsNewPairing {
                OnboardingAction("Back to pairing", perform: onBackToPairing)
            } else {
                OnboardingAction("Try again") { await test.run() }
            }
        }
    }

    private var secondary: OnboardingAction? {
        guard case let .failed(failure) = test.phase, failure.needsNewPairing else { return nil }
        return OnboardingAction("Try again") { await test.run() }
    }

    private var back: OnboardingBack { test.failure == .pinMismatch ? .hidden : .flow }
}

/// One check of the connection test as a fact row: a symbol and word for waiting, checking, passed or failed.
struct ConnectionCheckRow: View {
    let check: ConnectionCheck
    let state: ConnectionCheckState

    var body: some View {
        OnboardingFactRow(symbol: symbol, title: state == .passed ? check.passedTitle : check.title, detail: detail, tone: tone)
            .accessibilityIdentifier("onboarding.check.\(check.rawValue)")
    }

    private var symbol: String {
        switch state {
        case .pending: "clock"
        case .running: "circle.dotted"
        case .passed: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private var tone: OnboardingFactTone {
        switch state {
        case .pending: .pending
        case .running: .accent
        case .passed: .good
        case .failed: .bad
        }
    }

    private var detail: String? { state == .passed ? nil : state.summary }
}

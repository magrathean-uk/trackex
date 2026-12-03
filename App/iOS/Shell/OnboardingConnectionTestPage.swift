import SwiftUI
import TrackexCore
import TrackexUI

/// Page 6 tests the new pairing with one authenticated history read (docs/design/DESIGN.md, "First run").
/// `ConnectionTest` shows the result in three steps and displays any failure at the step it prevented.
/// Continue is available after all steps pass. Returning to Connect keeps the saved pairing until a replacement
/// succeeds. A certificate mismatch hides the flow's Back action and offers Try again as well as Back to pairing.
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
                OnboardingAction("Back to Pairing", perform: onBackToPairing)
            } else {
                OnboardingAction("Try Again") { await test.run() }
            }
        }
    }

    private var secondary: OnboardingAction? {
        guard case let .failed(failure) = test.phase, failure.needsNewPairing else { return nil }
        return OnboardingAction("Try Again") { await test.run() }
    }

    private var back: OnboardingBack { test.failure == .pinMismatch ? .hidden : .flow }
}

/// One check of the connection test as a row: the check's title and a status word for waiting, checking, passed
/// or failed (the failure's own detail under the title).
struct ConnectionCheckRow: View {
    let check: ConnectionCheck
    let state: ConnectionCheckState

    var body: some View {
        MagraRow(state == .passed ? check.passedTitle : check.title, subtitle: subtitle, status: status)
            .padding(.horizontal, MagraSpace.cardPadding)
            .accessibilityIdentifier("onboarding.check.\(check.rawValue)")
    }

    private var status: MagraStatus {
        switch state {
        case .pending: MagraStatus(state.summary, tone: .neutral)
        case .running: MagraStatus(state.summary, tone: .info)
        case .passed: MagraStatus(state.summary, tone: .success)
        case .failed: MagraStatus("Failed", tone: .danger)
        }
    }

    private var subtitle: String? {
        if case let .failed(failure) = state { failure.detail } else { nil }
    }
}

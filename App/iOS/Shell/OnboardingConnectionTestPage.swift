import SwiftUI
import TrackexCore
import TrackexUI

/// Page 6 tests the new pairing with one authenticated history read (docs/design/DESIGN.md, "First run").
/// `ConnectionTest` shows the result in three steps and displays any failure at the step it prevented.
/// Continue is the primary action after all steps pass. Returning to Connect keeps the saved pairing until a
/// replacement succeeds. A failure that needs no new pairing also offers Continue Anyway: the pairing is saved, and the hub may
/// only be asleep or out of reach from here. A certificate mismatch hides the flow's Back action and offers Try Again
/// as well as Back to Pairing.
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

    /// A tick and a success title only once every check passed; running, idle (including cancelled) and failed
    /// each have their own.
    private var symbol: String { test.failure?.symbol ?? ConnectionHeading.symbol(test.phase.run) }

    private var title: String { test.failure?.title ?? ConnectionHeading.title(test.phase.run) }

    /// A failure's message; otherwise only the hub's host, since the rows already say what was checked.
    private var message: String? {
        if let failure = test.failure { return failure.message(hubIsLocal: test.hubIsLocal) }
        return test.hubHost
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
        guard case let .failed(failure) = test.phase else { return nil }
        guard failure.needsNewPairing else { return OnboardingAction("Continue Anyway", perform: onContinue) }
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
        LabeledContent {
            status
        } label: {
            VStack(alignment: .leading, spacing: MagraSpace.stack) {
                Text(state == .passed ? check.passedTitle : check.title).foregroundStyle(MagraColor.text)
                if let subtitle { Text(subtitle).font(MagraType.caption).foregroundStyle(MagraColor.text2) }
            }
        }
        .padding(.vertical, MagraSpace.s)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("onboarding.check.\(check.rawValue)")
    }

    private var status: MagraStatus {
        switch state {
        case .pending, .notChecked: MagraStatus(state.summary, tone: .neutral)
        case .running: MagraStatus(state.summary, tone: .info)
        case .passed: MagraStatus(state.summary, tone: .success)
        case .failed: MagraStatus("Failed", tone: .danger)
        }
    }

    private var subtitle: String? {
        if case let .failed(failure) = state { failure.detail } else { nil }
    }
}

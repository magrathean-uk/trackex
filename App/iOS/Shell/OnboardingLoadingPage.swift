import SwiftUI
import TrackexCore
import TrackexUI

// Page 8 of first run (docs/design/DESIGN.md, "First run", page 8; 08-loading, load-failed, loading-no-health,
// alerts and later-alerts mock-ups). Named stages with the active one, real elapsed time and a fraction only for
// a known total (`OnboardingReadiness`), then the stop-alert hand-off, then the Map tab whatever the answer.

/// Page 8: the loading stages, then the notification hand-off, then `onFinish` (the Map tab). With
/// `hubDeferred` ("Set Up Later" on page 4 or 5, once page 7 settled the zones) only the hand-off shows.
/// "Continue in the Background" is always there, and a long Health import is never waited for.
struct OnboardingLoadingPage: View {
    let model: AppModel
    let hubDeferred: Bool
    let onFinish: @MainActor () -> Void
    @State private var runner: OnboardingReadinessRunner
    @State private var handOff = false
    @State private var handedOff = false
    @State private var retryTask: Task<Void, Never>?

    init(model: AppModel, hubDeferred: Bool, onFinish: @escaping @MainActor () -> Void) {
        self.model = model
        self.hubDeferred = hubDeferred
        self.onFinish = onFinish
        _runner = State(initialValue: OnboardingReadinessRunner(source: model))
    }

    var body: some View {
        Group {
            if handOff || hubDeferred { handOffPage } else { stagesPage }
        }
        .task {
            if hubDeferred {
                // "Set Up Later" with notifications already answered: nothing to ask, straight to the map.
                if !(await model.notificationsNeedAsking()) { onFinish() }
            } else {
                await drive()
            }
        }
        .onDisappear { retryTask?.cancel() }
    }

    // MARK: Hand-off

    private var handOffPage: some View {
        OnboardingPage(
            symbol: "bell.fill", title: OnboardingCopy.Notifications.title,
            message: OnboardingCopy.Notifications.message,
            primary: OnboardingAction(OnboardingCopy.Notifications.primary) {
                await model.requestNotifications()
                onFinish()
            },
            secondary: OnboardingAction(OnboardingCopy.Notifications.secondary) { onFinish() })
    }

    /// Asks for notifications only while they were never asked; otherwise straight to the map. Once only.
    private func continueToMap() async {
        guard !handedOff else { return }
        handedOff = true
        retryTask?.cancel()
        if await model.notificationsNeedAsking() {
            handOff = true
        } else {
            onFinish()
        }
    }

    // MARK: Stages

    /// Runs the stages; moves on by itself once they are ready (a long Health import carries on behind).
    private func drive() async {
        await runner.run()
        if !Task.isCancelled, runner.phase == .ready { await continueToMap() }
    }

    /// Try again returns at once, so "Continue in the Background" is never blocked behind the run.
    private func tryAgain() {
        retryTask?.cancel()
        retryTask = Task { await drive() }
    }

    private var failure: (id: OnboardingReadiness.StageID, cause: String)? {
        if case let .failed(id, cause) = runner.phase { return (id, cause) }
        return nil
    }

    private var stagesPage: some View {
        OnboardingPage(
            symbol: failure == nil ? "arrow.triangle.2.circlepath" : "exclamationmark.triangle.fill",
            title: failure.map { SetupFailureText.heading($0.id.kind) } ?? "Preparing your map", message: message,
            primary: failure == nil ? backgroundAction : OnboardingAction("Try Again") { tryAgain() },
            secondary: failure == nil ? nil : backgroundAction
        ) {
            VStack(alignment: .leading, spacing: MagraSpace.s) {
                OnboardingFactGroup {
                    ForEach(runner.readiness.stages) { stage in
                        OnboardingFactRow(symbol: stage.symbol, title: stage.title, detail: stage.detail, tone: stage.tone)
                            .accessibilityIdentifier("onboarding.stage.\(stage.id.rawValue)")
                    }
                }
                Text("Elapsed \(OnboardingReadiness.elapsedText(runner.elapsed))")
                    .font(MagraType.caption)
                    .foregroundStyle(MagraColor.text2)
                    .accessibilityIdentifier("onboarding.elapsed")
                if let fraction = runner.readiness.activeStage?.fraction {
                    ProgressView(value: fraction)
                        .accessibilityLabel(runner.readiness.activeStage?.title ?? "Progress")
                        .accessibilityIdentifier("onboarding.loading.progress")
                }
            }
        }
    }

    private var backgroundAction: OnboardingAction {
        OnboardingAction("Continue in the Background") { await continueToMap() }
    }

    /// The failed step's own words, or the long wait's for the step that is running. Only work that does carry
    /// on after leaving the page is described as carrying on (`SetupFailureText`).
    private var message: String? {
        switch runner.phase {
        case let .failed(id, _):
            SetupFailureText.message(id.kind)
        case .longWait:
            SetupFailureText.longWait((runner.readiness.activeStage?.id ?? .history).kind)
        case .working, .ready:
            nil
        }
    }
}

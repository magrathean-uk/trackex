import SwiftUI
import TrackexUI

// Page 8 of first run (docs/design/DESIGN.md, "First run", page 8; 08-loading, load-failed, loading-no-health,
// alerts and later-alerts mock-ups). Named stages with the active one, real elapsed time and a fraction only for
// a known total (`OnboardingReadiness`), then the stop-alert hand-off, then the Map tab whatever the answer.

/// Page 8: the loading stages, then the notification hand-off, then `onFinish` (the Map tab). With
/// `hubDeferred` ("Set Up Later" on page 4 or 5) only the hand-off shows. "Continue in the Background" is always
/// there, and a long Health import is never waited for.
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
            symbol: "bell.fill", title: "Know if tracking stops",
            message: "Allow a notification if Trackex stops recording and needs your attention.",
            primary: OnboardingAction("Allow Notifications") {
                await model.requestNotifications()
                onFinish()
            },
            secondary: OnboardingAction("Not Now") { onFinish() })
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
            title: failure == nil ? "Preparing your map" : "Import interrupted", message: message,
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
                    MagraMeter(share: fraction, tint: .accentColor, label: runner.readiness.activeStage?.title ?? "Progress")
                        .accessibilityIdentifier("onboarding.loading.progress")
                        .accessibilityIdentifier("onboarding.loading.progress")
                }
            }
        }
    }

    private var backgroundAction: OnboardingAction {
        OnboardingAction("Continue in the Background") { await continueToMap() }
    }

    private var message: String {
        switch runner.phase {
        case let .failed(id, _):
            id == .health
                ? "Your saved routes are available. Try again now or finish importing later."
                : "Some of this did not finish. Try again now, or continue and Trackex keeps going in the background."
        case .longWait:
            "This is taking a while. History can finish in the background, so you can carry on now."
        case .working, .ready:
            runner.readiness.includesHealth
                ? "You can keep using Trackex while the rest of your history arrives."
                : "Reading history from your hub."
        }
    }
}

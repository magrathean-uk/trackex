import SwiftUI
import TrackexUI

/// The watch app's status screen, laid out to fit the 49 mm Ultra 2 without scrolling: the state glyph over
/// the state word, one caption carrying phone presence, points waiting and the last handover, and one
/// full-width control (`docs/design/mockups/watch.html`).
struct WatchStatusView: View {
    let model: WatchStatusModel
    @State private var showDiagnostics = false
    /// Always On dims the screen: the control is drawn as an outline, and the glyph, word and caption stay.
    @Environment(\.isLuminanceReduced) private var luminanceReduced

    var body: some View {
        let status = model.status
        VStack(spacing: 0) {
            Image(systemName: status.glyph)
                .font(TTType.watchGlyph)
                .foregroundStyle(colour(for: status.tone))
                .accessibilityHidden(true)
            Text(status.label)
                .font(TTType.watchState)
                .foregroundStyle(stateColour(for: status.tone))
                .padding(.top, TTSpace.xs)
                .onLongPressGesture(minimumDuration: 1) { showDiagnostics = true }
            caption
                .padding(.top, TTSpace.s)
            Spacer(minLength: TTSpace.s)
            control(for: status)
                .padding(.horizontal, TTSpace.m)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.surfaceBase)
        .sheet(isPresented: $showDiagnostics) {
            NavigationStack { WatchDiagnosticsView(tracker: model.tracker) }
        }
    }

    private var caption: some View {
        VStack(spacing: 0) {
            Text(model.phoneLine)
            Text(WatchCaption.handover(waiting: model.waitingPoints, last: model.lastHandover))
        }
        .font(TTType.watchCaption)
        .foregroundStyle(Color.textSecondary)
        .accessibilityElement(children: .combine)
    }

    private func control(for status: WatchStatus) -> some View {
        let filled = !luminanceReduced
        return Button { model.perform() } label: {
            Text(status.controlTitle)
                .font(TTType.watchControl)
                .frame(maxWidth: .infinity, minHeight: TTLayout.minimumTapTarget)
        }
        .buttonStyle(.plain)
        .foregroundStyle(filled && status.control != .stop ? Color.onFill : Color.textPrimary)
        .background {
            if filled {
                Capsule().fill(fill(for: status.control))
            } else {
                Capsule().strokeBorder(Color.textSecondary)
            }
        }
        .contentShape(Capsule())
        .accessibilityLabel(status.controlAccessibilityLabel)
    }

    private func fill(for control: WatchStatus.Control) -> Color {
        switch control {
        case .stop: .surfaceControl
        case .arm: .trackexAccent
        case .reArm: .statusError
        }
    }

    private func colour(for tone: WatchStatus.Tone) -> Color {
        switch tone {
        case .accent: .trackexAccent
        case .secondary: .textSecondary
        case .pending: .statusPending
        case .error: .statusError
        }
    }

    /// The word takes the state colour, except in the quiet grey states, where it stays primary text as in
    /// the mockup.
    private func stateColour(for tone: WatchStatus.Tone) -> Color {
        tone == .secondary ? .textPrimary : colour(for: tone)
    }
}

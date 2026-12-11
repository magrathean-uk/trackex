import SwiftUI
import TrackexUI

/// The watch app's status screen (`docs/design/mockups/watch.html`), on magra's Watch tokens (`WatchColorRoles`,
/// the `MagraType` and `MagraSpace` mirror): the state glyph beside the state word
/// (`watch.state`), one caption with the phone line and, once there is one to report, the handover line, and one full-width control
/// (`watch.control`). At the default text size it fits the 49 mm Ultra 2 on one screen; with larger text
/// the whole column scrolls with the Crown, the control included. Nothing is forced onto one line or scaled
/// to fit.
struct WatchStatusView: View {
    let model: WatchStatusModel
    @State private var showDiagnostics = false
    /// Always On dims the screen: the control is drawn as an outline, and the glyph, word and caption stay.
    @Environment(\.isLuminanceReduced) private var luminanceReduced

    var body: some View {
        let status = model.status
        ViewThatFits(in: .vertical) {
            column(status, fills: true)
            ScrollView { column(status, fills: false) }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WatchColorRoles.ground)
        .sheet(isPresented: $showDiagnostics) {
            NavigationStack { WatchDiagnosticsView(tracker: model.tracker) }
        }
    }

    /// The glyph, word, caption and control; `fills` pushes the control to the foot of one screen.
    private func column(_ status: WatchStatus, fills: Bool) -> some View {
        VStack(spacing: 0) {
            // The state row takes the narrower inset so a two-word state still fits beside its glyph on one
            // line on a 42 mm watch; it is centred, so a state that fitted already does not move.
            state(status)
                .padding(.horizontal, MagraSpace.s)
            Group {
                caption
                    .padding(.top, MagraSpace.s)
                if fills {
                    Spacer(minLength: MagraSpace.s)
                } else {
                    Color.clear.frame(height: MagraSpace.s)
                }
                control(for: status)
            }
            .padding(.horizontal, MagraSpace.m)
        }
    }

    /// The glyph beside the word, baseline aligned 8 pt apart, in every state. Where the word does not fit beside
    /// the glyph on one line it breaks into two lines, still beside it ("Location" / "off" on a 42 mm watch);
    /// only where even that does not fit (the largest text sizes) does the glyph sit above the word. A one-second
    /// hold opens the pilot diagnostics, also as a VoiceOver action, where `DiagnosticsAccess` allows it (never in
    /// an App Store install).
    private func state(_ status: WatchStatus) -> some View {
        let glyph = Image(systemName: status.glyph)
            .font(TrackexType.watchGlyph)
            .foregroundStyle(colour(for: status.tone))
            .accessibilityHidden(true)
        let ink = stateColour(for: status.tone)
        let word = Text(status.label)
            .font(MagraType.section)
            .foregroundStyle(ink)
            .fixedSize(horizontal: false, vertical: true)
        let row = ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: MagraSpace.s) { glyph; word.fixedSize() }
            HStack(alignment: .firstTextBaseline, spacing: MagraSpace.s) {
                glyph
                VStack(spacing: 0) {
                    ForEach(status.labelLines, id: \.self) { line in
                        Text(line).font(MagraType.section).foregroundStyle(ink).fixedSize()
                    }
                }
            }
            VStack(spacing: MagraSpace.xs) { glyph; word }
        }
        .frame(maxWidth: .infinity, minHeight: MagraLayout.minimumTapTarget)
        .contentShape(Rectangle())
        return Group {
            if DiagnosticsAccess.isAvailable {
                row
                    .onLongPressGesture(minimumDuration: 1) { showDiagnostics = true }
                    .accessibilityElement(children: .combine)
                    .accessibilityAction(named: "Open diagnostics") { showDiagnostics = true }
            } else {
                row.accessibilityElement(children: .combine)
            }
        }
        // One label however the word is broken: "Not armed", never "Not, armed".
        .accessibilityLabel(status.label)
        .accessibilityIdentifier("watch.state")
    }

    private var caption: some View {
        VStack(spacing: 0) {
            Text(model.phoneLine).fixedSize(horizontal: false, vertical: true)
            // No line until there is a hand-over, or points waiting, to report (B10).
            let handover = WatchCaption.handover(
                waiting: model.waitingPoints, unsaved: model.unsavedPoints, last: model.lastHandover)
            if let handover { Text(handover).fixedSize(horizontal: false, vertical: true) }
        }
        .font(MagraType.caption.monospacedDigit())
        .foregroundStyle(WatchColorRoles.text2)
        .accessibilityElement(children: .combine)
    }

    private func control(for status: WatchStatus) -> some View {
        let filled = !luminanceReduced
        let shape = RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous)
        let ink: Color = switch (filled, status.control) {
        case (true, .arm), (true, .reArm): WatchColorRoles.onAccent
        default: WatchColorRoles.text
        }
        return Button { model.perform() } label: {
            Text(status.controlTitle)
                .font(MagraType.bodyEmphasized)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, MagraSpace.xs)
                .frame(maxWidth: .infinity, minHeight: MagraLayout.minimumTapTarget)
        }
        .buttonStyle(.plain)
        .foregroundStyle(ink)
        .background {
            if filled {
                shape.fill(fill(for: status.control))
            } else {
                shape.strokeBorder(WatchColorRoles.text2, lineWidth: 1)
            }
        }
        .contentShape(shape)
        .accessibilityLabel(status.controlAccessibilityLabel)
        .accessibilityIdentifier("watch.control")
    }

    private func fill(for control: WatchStatus.Control) -> Color {
        switch control {
        case .stop: WatchColorRoles.well
        case .arm: WatchColorRoles.accent
        case .reArm: WatchColorRoles.danger
        }
    }

    private func colour(for tone: WatchStatus.Tone) -> Color {
        switch tone {
        case .accent: WatchColorRoles.accent
        case .secondary: WatchColorRoles.text2
        case .pending: WatchColorRoles.warning
        case .error: WatchColorRoles.danger
        }
    }

    /// The word takes the state colour, except in the quiet grey states, where it stays primary text as in
    /// the mockup.
    private func stateColour(for tone: WatchStatus.Tone) -> Color {
        tone == .secondary ? WatchColorRoles.text : colour(for: tone)
    }
}

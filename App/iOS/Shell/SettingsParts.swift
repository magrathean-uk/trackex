import SwiftUI
import TrackexCore
import TrackexStore
import TrackexTracking
import TrackexUI

/// The tracking state at the top of Settings (`settings.header`), the list's first row: the phone's own tracking
/// state from the Location setting, the restore wait and the engine's zone sleep, never from the queue or the
/// watch. The state as a word in its tone, one sentence, and while stopped the cause (`settings.stopCause`) with
/// Fix (`settings.fix`), a small bordered system button (G, 24 Nov 2026).
struct TrackingCard: View {
    enum State: Equatable {
        /// What the engine has delivered (#286): recording needs a saved point. `lastSaved` is the newest saved
        /// point, kept for the line under a state that has none yet this run.
        case live(TrackingEvidence.Live, lastSaved: Date?)
        case sleeping, restoring, checking
        case stopped(MapStopCause)
        /// Sample data is on: nothing is recorded (item 12G).
        case sample
    }

    let state: State
    let fix: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.m) {
            words
            fixButton
        }
        .padding(.vertical, MagraSpace.xs)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.header")
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: MagraSpace.xs) {
            Label {
                MagraStatus(title, tone: tone)
            } icon: {
                Image(systemName: symbol).foregroundStyle(tint)
            }
            if let explanation {
                Text(explanation)
                    .foregroundStyle(MagraColor.text2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(explanation.map { "\(title), \($0)" } ?? title)
        .accessibilityIdentifier(isStopped ? "settings.stopCause" : "settings.state")
    }

    @ViewBuilder private var fixButton: some View {
        if isStopped || isStalled {
            // G, 24 Nov 2026: no big Fix button; the system's bordered button at the regular size.
            Button("Fix", action: fix)
                .buttonStyle(.bordered)
                .frame(minHeight: MagraLayout.minimumTapTarget)
                .contentShape(Rectangle())
                .accessibilityIdentifier("settings.fix")
        }
    }

    private var isStopped: Bool {
        if case .stopped = state { return true }
        return false
    }

    /// A restart that got no location keeps Fix, so there is something to do about it.
    private var isStalled: Bool {
        if case .live(.restartStalled, _) = state { return true }
        return false
    }

    private var symbol: String {
        switch state {
        case let .live(live, _):
            switch live {
            case .recording: "location.fill"
            case .starting: "arrow.triangle.2.circlepath"
            case .restartStalled: "exclamationmark.triangle.fill"
            case .notRunning: "pause.circle"
            case .waitingForFix, .fixReceived: "location"
            }
        case .sleeping: "moon.fill"
        case .restoring: "pause.circle"
        case .checking: "clock"
        case .stopped: "location.slash.fill"
        case .sample: "map"
        }
    }

    private var tone: MagraStatus.Tone {
        switch state {
        case let .live(live, _):
            switch live {
            case .recording: .success
            case .restartStalled: .warning
            case .starting, .waitingForFix, .fixReceived: .info
            case .notRunning: .neutral
            }
        case .sleeping: .info
        case .restoring, .checking, .sample: .neutral
        case .stopped: .danger
        }
    }

    private var tint: Color {
        switch state {
        case let .live(live, _):
            switch live {
            case .recording: MagraColor.success
            case .restartStalled: MagraColor.warning
            case .starting, .waitingForFix, .fixReceived: MagraColor.info
            case .notRunning: MagraColor.text2
            }
        case .sleeping: MagraColor.info
        case .restoring, .checking, .sample: MagraColor.text2
        case .stopped: MagraColor.danger
        }
    }

    private var title: String {
        switch state {
        case let .live(live, _): TrackingLiveText.title(live)
        case .sleeping: "Sleeping in a zone"
        case .restoring: TrackingCardText.restoring
        case .checking: "Checking tracking"
        case .stopped: "Stopped"
        case .sample: DemoText.title
        }
    }

    private var explanation: String? {
        switch state {
        case let .live(live, lastSaved): TrackingLiveText.detail(live, lastSaved: lastSaved)
        case .sleeping: "Recording resumes when you leave."
        // The zone restore card under the Zones row explains the wait; the title alone says recording is held.
        case .restoring: nil
        case .checking: nil
        case let .stopped(cause): cause.message
        case .sample: DemoText.detail
        }
    }
}

/// Words of the tracking card that a test pins.
enum TrackingCardText {
    /// A fresh install records nothing until its zones are settled (DEC-062), also after "Set Up Later". The card's
    /// title; the zone restore card says why and offers the choices.
    static let restoring = "Recording on hold"
}

/// A Settings group: a grouped list section under an optional header.
struct SettingsSection<Content: View>: View {
    let title: String
    let footer: String?
    @ViewBuilder let content: Content

    init(_ title: String, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        Section {
            content
        } header: {
            // No header where it would only repeat the screen's title.
            if !title.isEmpty { Text(title) }
        } footer: {
            if let footer { Text(footer) }
        }
    }
}

/// A Settings row: a symbol and title, an optional value trailing, as the system list draws it. With a `page`
/// it is a navigation link the stack pushes, with its disclosure; otherwise a button, with `arrow.up.forward`
/// for a row that leaves the app (N9). The whole row is the hit region.
struct SettingsRow: View {
    let symbol: String
    let title: String
    let value: String?
    var symbolTint: Color?
    var valueSymbol: String?
    var valueTint: Color?
    /// What VoiceOver reads for the value when the shown words are shortened; the shown value otherwise.
    var spoken: String?
    /// Opens outside the app (Safari), so the trailing mark is an outward arrow.
    var external = false
    var role: ButtonRole?
    var page: SettingsPage?
    var action: () -> Void = {}

    var body: some View {
        Group {
            if let page {
                NavigationLink(value: page) { content }
            } else {
                Button(role: role, action: action) { content }
            }
        }
        .accessibilityLabel(title)
        .accessibilityValue(spoken ?? value ?? "")
        .accessibilityAddTraits(external ? .isLink : [])
    }

    private var content: some View {
        LabeledContent {
            HStack(spacing: MagraSpace.xs) {
                valueText
                if external {
                    Image(systemName: "arrow.up.forward")
                        .font(MagraType.caption)
                        .foregroundStyle(MagraColor.text3)
                        .accessibilityHidden(true)
                }
            }
        } label: {
            Label {
                Text(title).foregroundStyle(role == .destructive ? MagraColor.danger : MagraColor.text)
            } icon: {
                Image(systemName: symbol).foregroundStyle(symbolTint ?? Color.accentColor)
            }
        }
    }

    @ViewBuilder private var valueText: some View {
        if let value {
            HStack(spacing: MagraSpace.xs) {
                if let valueSymbol {
                    Image(systemName: valueSymbol)
                        .font(MagraType.caption)
                        .foregroundStyle(valueTint ?? MagraColor.text2)
                }
                Text(value)
                    .monospacedDigit()
                    .foregroundStyle(valueTint ?? MagraColor.text2)
            }
        }
    }
}

/// A read-only row: symbol, title and value as one element. A nil value is unknown: it reads "Unavailable",
/// spoken "Not available".
struct SettingsReading: View {
    let symbol: String
    let title: String
    let value: String?
    var spoken: String?
    var tint: Color?
    let identifier: String

    var body: some View {
        LabeledContent {
            Text(value ?? "Unavailable")
                .monospacedDigit()
                .foregroundStyle(tint ?? MagraColor.text2)
        } label: {
            Label(title, systemImage: symbol)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value == nil ? "Not available" : (spoken ?? value ?? ""))
        .accessibilityIdentifier(identifier)
    }
}

/// A short status line in its own row under the row it explains, in the warning tone.
struct SettingsRowNote: View {
    let text: String
    let identifier: String

    var body: some View {
        Text(text)
            .font(MagraType.footnote)
            .foregroundStyle(MagraColor.warning)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(identifier)
    }
}

extension StatusHeadline.Tone {
    /// The magra ink for a status tone on a card.
    var magraColor: Color {
        switch self {
        case .ok: MagraColor.success
        case .pending: MagraColor.warning
        case .error: MagraColor.danger
        case .neutral: MagraColor.text2
        }
    }
}

/// The Zones row's warning that the backup's zones were not restored.
enum ZonesRowWarning {
    /// Nil when there is nothing to warn about, and before the zones are settled: the restore card under the row
    /// says it then, with the start choices.
    static func text(_ refusal: ZoneBackup.Refusal?, settled: Bool) -> String? {
        guard settled, let refusal else { return nil }
        return ZoneRestoreText.refusalDetail(refusal, settled: true)
    }
}

enum StopAlertsText {
    /// The Stop alerts row shows only while alerts are off or were never asked; allowed or unknown hides it.
    static func showsRow(_ answer: PermissionAnswer?) -> Bool {
        answer == .refused || answer == .notAsked
    }

    static func value(_ answer: PermissionAnswer?) -> String {
        switch answer {
        case .granted?, .limited?: "Allowed"
        case .refused?: "Off"
        case .notAsked?: "Not requested"
        case nil: "Unavailable"
        }
    }
}

extension SettingsRoot {
    // MARK: Tracking card

    var trackingState: TrackingCard.State {
        if model.services.demo.isOn { return .sample }
        let live = model.trackingEvidence.live(engineRunning: model.services.engine.isRunning)
        let lastSaved = model.trackingEvidence.lastSavedAt
        if let stopCause {
            // A restart in progress, or one that got no location, shows its own state for a runtime stop. A
            // Location setting that blocks tracking stays Stopped: a restart cannot fix it.
            if stopCause == .paused, live == .starting || live == .restartStalled { return .live(live, lastSaved: lastSaved) }
            return .stopped(stopCause)
        }
        if !model.zonesSettled { return .restoring }
        if location == nil { return .checking }
        if model.zoneSleeping { return .sleeping }
        return .live(live, lastSaved: lastSaved)
    }

    /// A confirmed runtime stop re-arms tracking; Location never asked is requested; any other permission cause
    /// opens the system settings.
    var fix: () -> Void {
        // A stalled restart re-arms again; nothing else leaves a Fix on a card that is not stopped.
        let model = model
        let stalled = model.trackingEvidence.live(engineRunning: model.services.engine.isRunning) == .restartStalled
        let action = stopCause?.fixAction ?? (stalled ? MapStopCause.FixAction.rearm : nil)
        return {
            switch action {
            case .rearm?: Task { await model.rearmTracking() }
            case .requestLocation?: Task { await model.requestLocationAndStart() }
            case .openSystemSettings?, nil: PermissionRequester.openSystemSettings()
            }
        }
    }
}

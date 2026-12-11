import SwiftUI
import TrackexUI

/// The tracking card at the top of Settings (`settings.header`): the phone's own tracking state from the
/// Location setting, the restore wait and the engine's zone sleep, never from the queue or the watch. It is the
/// screen's status card: the state as a word in its tone, one sentence, and while stopped the cause
/// (`settings.stopCause`) with Fix (`settings.fix`), a secondary button on a 44 pt hit area (G, 24 Nov 2026).
struct TrackingCard: View {
    enum State: Equatable {
        case recording, sleeping, restoring, checking
        case stopped(MapStopCause)
        /// Sample data is on: nothing is recorded (item 12G).
        case sample
    }

    let state: State
    let fix: () -> Void

    var body: some View {
        MagraCard {
            VStack(alignment: .leading, spacing: MagraSpace.m) {
                words
                fixButton
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.header")
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: MagraSpace.xs) {
            HStack(alignment: .firstTextBaseline, spacing: MagraSpace.s) {
                Image(systemName: symbol)
                    .font(MagraType.cardTitle)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                MagraStatus(title, tone: tone)
            }
            if let explanation {
                Text(explanation)
                    .font(MagraType.body)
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
        if isStopped {
            Button("Fix", action: fix)
                .buttonStyle(MagraSecondaryButtonStyle())
                .accessibilityIdentifier("settings.fix")
        }
    }

    private var isStopped: Bool {
        if case .stopped = state { return true }
        return false
    }

    private var symbol: String {
        switch state {
        case .recording: "location.fill"
        case .sleeping: "moon.fill"
        case .restoring: "pause.circle"
        case .checking: "clock"
        case .stopped: "location.slash.fill"
        case .sample: "map"
        }
    }

    private var tone: MagraStatus.Tone {
        switch state {
        case .recording: .success
        case .sleeping: .info
        case .restoring, .checking, .sample: .neutral
        case .stopped: .danger
        }
    }

    private var tint: Color {
        switch state {
        case .recording: MagraColor.success
        case .sleeping: MagraColor.info
        case .restoring, .checking, .sample: MagraColor.text2
        case .stopped: MagraColor.danger
        }
    }

    private var title: String {
        switch state {
        case .recording: "Recording"
        case .sleeping: "Sleeping in a zone"
        case .restoring: TrackingCardText.restoring
        case .checking: "Checking tracking"
        case .stopped: "Stopped"
        case .sample: DemoText.title
        }
    }

    private var explanation: String? {
        switch state {
        case .recording: nil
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

/// A Settings group: a section header over one card of hairline-separated rows.
struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        if title.isEmpty {
            // No header where it would only repeat the screen's title.
            card
        } else {
            MagraSection(title) { card }
        }
    }

    private var card: some View {
        MagraCard(padding: 0) {
            VStack(spacing: 0) { content }
        }
    }
}

/// The 29 pt rounded symbol tile: the accent ink on a light accent wash, or a status tint for a glyph that
/// reports a condition. Decorative: VoiceOver reads the row's words.
struct SettingsTile: View {
    let symbol: String
    var tint: Color?

    var body: some View {
        let ink = tint ?? Color.accentColor
        Image(systemName: symbol)
            .font(MagraType.label)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .foregroundStyle(ink)
            .frame(width: MagraLayout.settingsTile, height: MagraLayout.settingsTile)
            .background(
                ink.opacity(MagraOpacity.tint),
                in: RoundedRectangle(cornerRadius: MagraRadius.settingsTile, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A row's tile beside its words. At the standard text sizes the tile stays centred on the row. At the
/// accessibility sizes, where titles wrap, the row aligns on the first text baseline (as `OnboardingFactRow`) and
/// the tile centres on the title's first line: a hidden one-line stand-in in the title's font carries that baseline.
struct SettingsRowLine<Content: View>: View {
    let tile: SettingsTile
    @ViewBuilder let content: Content
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            HStack(alignment: .firstTextBaseline, spacing: MagraSpace.m) {
                Text(verbatim: " ")
                    .font(MagraType.bodyEmphasized)
                    .hidden()
                    .frame(width: MagraLayout.settingsTile)
                    .frame(minHeight: MagraLayout.settingsTile)
                    .overlay { tile }
                    .accessibilityHidden(true)
                content
            }
        } else {
            HStack(spacing: MagraSpace.m) {
                tile
                content
            }
        }
    }
}

/// A destination row: tile, title, optional value and a chevron, or `arrow.up.right` for a row that leaves the app
/// (N9). The whole row is the hit region.
struct SettingsRow: View {
    let symbol: String
    let title: String
    let value: String?
    var symbolTint: Color?
    var valueSymbol: String?
    var valueTint: Color?
    /// What VoiceOver reads for the value when the shown words are shortened; the shown value otherwise.
    var spoken: String?
    /// Opens outside the app (Safari), so the trailing mark is an outward arrow, not a push chevron.
    var external = false
    var role: ButtonRole?
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            SettingsRowLine(tile: SettingsTile(symbol: symbol, tint: symbolTint)) {
                SettingsRowText(title: title, titleTint: role == .destructive ? MagraColor.danger : nil) { valueText }
                Group {
                    if external { Image(systemName: "arrow.up.right") } else { Image(magra: .chevronRight) }
                }
                .font(MagraType.caption)
                .foregroundStyle(MagraColor.text3)
                .accessibilityHidden(true)
            }
            .padding(.horizontal, MagraSpace.cardPadding)
            .padding(.vertical, MagraSpace.s)
            .frame(maxWidth: .infinity, minHeight: MagraLayout.rowMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(MagraPlainButtonStyle())
        .accessibilityLabel(title)
        .accessibilityValue(spoken ?? value ?? "")
        .accessibilityAddTraits(external ? .isLink : [])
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
                    .font(MagraType.body.monospacedDigit())
                    .foregroundStyle(valueTint ?? MagraColor.text2)
            }
        }
    }
}

/// A read-only row: tile, title and value as one element. A nil value is unknown: it reads "Unavailable",
/// spoken "Not available".
struct SettingsReading: View {
    let symbol: String
    let title: String
    let value: String?
    var spoken: String?
    var tint: Color?
    let identifier: String

    var body: some View {
        SettingsRowLine(tile: SettingsTile(symbol: symbol)) {
            SettingsRowText(title: title) {
                Text(value ?? "Unavailable")
                    .font(MagraType.body.monospacedDigit())
                    .foregroundStyle(tint ?? MagraColor.text2)
            }
        }
        .padding(.horizontal, MagraSpace.cardPadding)
        .padding(.vertical, MagraSpace.s)
        .frame(maxWidth: .infinity, minHeight: MagraLayout.rowMinHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value == nil ? "Not available" : (spoken ?? value ?? ""))
        .accessibilityIdentifier(identifier)
    }
}

/// The one layout rule of every Settings row (item 1A): title left and value right, each on one line, when
/// both fit; otherwise the value under the title, both wrapping, as at the accessibility sizes. Nothing is
/// truncated or scaled to fit (DESIGN.md, "Settings").
struct SettingsRowText<Value: View>: View {
    let title: String
    var titleTint: Color?
    @ViewBuilder let value: Value
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            stacked
        } else {
            ViewThatFits(in: .horizontal) {
                inline
                stacked
            }
        }
    }

    /// Both texts at their full one-line width, so this layout fits only when neither would wrap.
    private var inline: some View {
        HStack(spacing: MagraSpace.s) {
            // magra-allow: truncation a fit probe: fixedSize keeps the full text, ViewThatFits stacks it instead.
            titleText.lineLimit(1).fixedSize()
            Spacer(minLength: MagraSpace.s)
            // magra-allow: truncation a fit probe: fixedSize keeps the full text, ViewThatFits stacks it instead.
            value.lineLimit(1).fixedSize()
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: MagraSpace.stack) {
            titleText.fixedSize(horizontal: false, vertical: true)
            value.fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleText: Text {
        Text(title).font(MagraType.bodyEmphasized).foregroundStyle(titleTint ?? MagraColor.text)
    }
}

/// A full-width hairline between Settings rows.
struct SettingsDivider: View {
    var body: some View {
        Rectangle()
            .fill(MagraColor.hairline)
            .frame(height: MagraLayout.hairlineWidth)
    }
}

/// A short status line under the row it explains, inset to the row titles, in the warning tone.
struct SettingsRowNote: View {
    let text: String
    let identifier: String

    var body: some View {
        Text(text)
            .font(MagraType.footnote)
            .foregroundStyle(MagraColor.warning)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, MagraSpace.cardPadding + MagraLayout.settingsTile + MagraSpace.m)
            .padding(.trailing, MagraSpace.cardPadding)
            .padding(.bottom, MagraSpace.m)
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

import SwiftUI
import TrackexUI

/// The tracking card at the top of Settings (`settings.header`): the phone's own tracking state from the
/// Location setting, the restore wait and the engine's zone sleep, never from the queue or the watch. While
/// stopped it names the cause (`settings.stopCause`) and offers Fix (`settings.fix`), a small plain accent
/// text button padded to a 44 pt hit area (G, 24 Nov 2026).
struct TrackingCard: View {
    enum State: Equatable {
        case recording, sleeping, restoring, checking
        case stopped(MapStopCause)
        /// Sample data is on: nothing is recorded (item 12G).
        case sample
    }

    let state: State
    let fix: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: TTSpace.m) {
                    glyph
                    words
                    fixButton
                }
            } else {
                HStack(alignment: .center, spacing: TTSpace.m) {
                    glyph
                    words
                    Spacer(minLength: TTSpace.s)
                    fixButton
                }
            }
        }
        .padding(TTSpace.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous).strokeBorder(Color.hairline, lineWidth: 0.5))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.header")
    }

    private var glyph: some View {
        Image(systemName: symbol)
            .font(TTType.section)
            .foregroundStyle(tint)
            .accessibilityHidden(true)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(TTType.section)
                .foregroundStyle(Color.textPrimary)
            Text(explanation)
                .font(TTType.footnote)
                .foregroundStyle(Color.textSecondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(explanation)")
        .accessibilityIdentifier(isStopped ? "settings.stopCause" : "settings.state")
    }

    @ViewBuilder private var fixButton: some View {
        if isStopped {
            Button(action: fix) {
                Text("Fix")
                    .font(TTType.rowTitle.weight(.semibold))
                    .foregroundStyle(Color.trackexAccent)
                    .frame(minWidth: TTLayout.minimumTapTarget, minHeight: TTLayout.minimumTapTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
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
        case .restoring: "circle.dashed"
        case .checking: "clock"
        case .stopped: "location.slash.fill"
        case .sample: "map"
        }
    }

    private var tint: Color {
        switch state {
        case .recording: .statusOK
        case .sleeping: .trackexAccent
        case .restoring, .checking, .sample: .textSecondary
        case .stopped: .statusError
        }
    }

    private var title: String {
        switch state {
        case .recording: "Recording"
        case .sleeping: "Sleeping in a zone"
        case .restoring: "Restoring zones"
        case .checking: "Checking tracking"
        case .stopped: "Stopped"
        case .sample: DemoText.title
        }
    }

    private var explanation: String {
        switch state {
        case .recording: "Location tracking is on."
        case .sleeping: "Recording resumes when you leave."
        case .restoring: "Nothing inside your zones is recorded until they are back."
        case .checking: "Reading the phone's tracking state."
        case let .stopped(cause): cause.message
        case .sample: DemoText.detail
        }
    }
}

/// A Settings group: a section heading 8 pt above one raised, hairline-bordered surface.
struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TTSpace.s) {
            TTListSectionHeader(title)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) { content }
                .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous)
                        .strokeBorder(Color.hairline, lineWidth: 0.5))
        }
    }
}

/// The 30 pt rounded symbol tile in its 34 pt column: accent on a light accent tint, or a status tint for a
/// glyph that reports a condition. Decorative: VoiceOver reads the row's words.
struct SettingsTile: View {
    let symbol: String
    var tint: Color?

    var body: some View {
        Image(systemName: symbol)
            .font(TTType.bodyText)
            .foregroundStyle(tint ?? Color.trackexAccent)
            .frame(width: TTLayout.settingsIconSize, height: TTLayout.settingsIconSize)
            .background(
                (tint ?? Color.trackexAccent).opacity(TTOpacity.light),
                in: RoundedRectangle(cornerRadius: TTSpace.s, style: .continuous))
            .frame(width: TTLayout.settingsIconColumn)
            .accessibilityHidden(true)
    }
}

/// A destination row: tile, title, optional tabular value and a chevron. The whole row is the hit region.
struct SettingsRow: View {
    let symbol: String
    let title: String
    let value: String?
    var symbolTint: Color?
    var valueSymbol: String?
    var valueTint: Color?
    /// What VoiceOver reads for the value when the shown words are shortened; the shown value otherwise.
    var spoken: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: TTSpace.m) {
                SettingsTile(symbol: symbol, tint: symbolTint)
                SettingsRowText(title: title) { valueText }
                Image(systemName: "chevron.right")
                    .font(TTType.caption)
                    .foregroundStyle(Color.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, TTSpace.m)
            .padding(.vertical, TTSpace.s)
            .frame(maxWidth: .infinity, minHeight: TTLayout.settingsRowMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(spoken ?? value ?? "")
    }

    @ViewBuilder private var valueText: some View {
        if let value {
            HStack(spacing: TTSpace.xs) {
                if let valueSymbol {
                    Image(systemName: valueSymbol)
                        .font(TTType.caption)
                        .foregroundStyle(valueTint ?? Color.textSecondary)
                }
                Text(value)
                    .font(TTType.rowTitle.monospacedDigit())
                    .foregroundStyle(Color.textSecondary)
            }
        }
    }
}

/// A read-only row: tile, title and value as one element. A nil value is unknown: a dash, spoken
/// "Not available".
struct SettingsReading: View {
    let symbol: String
    let title: String
    let value: String?
    var spoken: String?
    var tint: Color?
    let identifier: String

    var body: some View {
        HStack(spacing: TTSpace.m) {
            SettingsTile(symbol: symbol)
            SettingsRowText(title: title) {
                Text(value ?? "-")
                    .font(TTType.rowTitle.monospacedDigit())
                    .foregroundStyle(tint ?? Color.textSecondary)
            }
        }
        .padding(.horizontal, TTSpace.m)
        .padding(.vertical, TTSpace.s)
        .frame(maxWidth: .infinity, minHeight: TTLayout.settingsRowMinHeight)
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
        HStack(spacing: TTSpace.s) {
            titleText.lineLimit(1).fixedSize()
            Spacer(minLength: TTSpace.s)
            value.lineLimit(1).fixedSize()
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 2) {
            titleText.fixedSize(horizontal: false, vertical: true)
            value.fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleText: Text {
        Text(title).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
    }
}

/// A hairline between Settings rows, starting at the text column.
struct SettingsDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.hairline)
            .frame(height: 0.5)
            .padding(.leading, TTSpace.m + TTLayout.settingsIconColumn + TTSpace.m)
    }
}

/// A short status line under the row it explains, inset to the row titles, in the pending tint.
struct SettingsRowNote: View {
    let text: String
    let identifier: String

    var body: some View {
        Text(text)
            .font(TTType.footnote)
            .foregroundStyle(Color.statusPending)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, TTLayout.settingsIconColumn + TTSpace.m + TTSpace.m)
            .padding(.trailing, TTSpace.m)
            .padding(.bottom, TTSpace.m)
            .accessibilityIdentifier(identifier)
    }
}

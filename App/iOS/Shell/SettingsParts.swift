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
        }
    }

    private var tint: Color {
        switch state {
        case .recording: .statusOK
        case .sleeping: .trackexAccent
        case .restoring, .checking: .textSecondary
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
        }
    }

    private var explanation: String {
        switch state {
        case .recording: "Location tracking is on."
        case .sleeping: "Recording resumes when you leave."
        case .restoring: "Nothing inside your zones is recorded until they are back."
        case .checking: "Reading the phone's tracking state."
        case let .stopped(cause): cause.message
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
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button(action: action) {
            HStack(spacing: TTSpace.m) {
                SettingsTile(symbol: symbol, tint: symbolTint)
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 2) {
                        titleText
                        valueText
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    titleText
                    Spacer(minLength: TTSpace.s)
                    valueText.multilineTextAlignment(.trailing)
                }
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
        .accessibilityValue(value ?? "")
    }

    private var titleText: some View {
        Text(title)
            .font(TTType.rowTitle)
            .foregroundStyle(Color.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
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
                    .fixedSize(horizontal: false, vertical: true)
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: TTSpace.m) {
            SettingsTile(symbol: symbol)
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    titleText
                    valueText
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                titleText
                Spacer(minLength: TTSpace.s)
                valueText.multilineTextAlignment(.trailing)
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

    private var titleText: some View {
        Text(title).font(TTType.rowTitle).foregroundStyle(Color.textPrimary).fixedSize(horizontal: false, vertical: true)
    }

    private var valueText: some View {
        Text(value ?? "-")
            .font(TTType.rowTitle.monospacedDigit())
            .foregroundStyle(tint ?? Color.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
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

import SwiftUI
import TrackexCore
import TrackexUI

/// Grouped facts: the system's group box with dividers between its rows (`OnboardingFactRow`, or any row view).
struct OnboardingFactGroup<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        GroupBox {
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 { Divider() }
                        row
                    }
                }
            }
        }
    }
}

/// The colour of a fact row's symbol: the accent for plain facts, a status colour where a state is reported
/// (the connection test and loading stages).
enum OnboardingFactTone: Sendable {
    case accent, good, bad, pending

    var color: Color {
        switch self {
        case .accent: .accentColor
        case .good: MagraColor.success
        case .bad: MagraColor.danger
        case .pending: MagraColor.text3
        }
    }
}

/// One row of an `OnboardingFactGroup`: an optional symbol, a title, an optional detail line and an optional
/// trailing accessory (a Copy button). The symbol is decorative; title and detail read as one element.
struct OnboardingFactRow<Accessory: View>: View {
    let symbol: String?
    let title: String
    let detail: String?
    let tone: OnboardingFactTone
    let accessory: Accessory

    init(symbol: String?, title: String, detail: String? = nil, tone: OnboardingFactTone = .accent,
         @ViewBuilder accessory: () -> Accessory) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.tone = tone
        self.accessory = accessory()
    }

    var body: some View {
        // The symbol sits on the title's line, not halfway down a row whose detail wraps.
        HStack(alignment: .firstTextBaseline, spacing: MagraSpace.m) {
            if let symbol {
                Image(systemName: symbol)
                    .font(MagraType.label)
                    .foregroundStyle(tone.color)
                    .frame(minWidth: MagraSpace.xl)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: MagraSpace.xs) {
                Text(title)
                    .font(MagraType.cardTitle)
                    .foregroundStyle(MagraColor.text)
                if let detail {
                    Text(detail)
                        .font(MagraType.footnote)
                        .foregroundStyle(MagraColor.text2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            accessory
        }
        .padding(.vertical, MagraSpace.s)
    }
}

extension OnboardingFactRow where Accessory == EmptyView {
    init(symbol: String?, title: String, detail: String? = nil, tone: OnboardingFactTone = .accent) {
        self.init(symbol: symbol, title: title, detail: detail, tone: tone) { EmptyView() }
    }
}

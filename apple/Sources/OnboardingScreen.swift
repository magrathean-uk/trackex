import MagraUI
import SwiftUI

/// Optional first-run introduction: three facts, one primary button, one floating glass secondary control.
struct OnboardingScreen: View {
    let finish: () -> Void

    private let points: [(icon: MagraIcon, title: String, body: String)] = [
        (.chartColumn, "Findings, not dashboards", "Each insight states what changed and over which period."),
        (.shield, "Trust is labelled", "Every derived figure says whether it is exact, derived or estimated."),
        (.circleX, "Missing data is named", "A value with no record reads Unavailable, never zero."),
    ]

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ScrollView {
                VStack(alignment: .leading, spacing: MagraSpace.xl) {
                    Text(MagraConfig.name)
                        .font(MagraType.sheetTitle)
                        .padding(.top, MagraLayout.buttonHeight + MagraSpace.xl)
                    ForEach(points, id: \.title) { point in
                        HStack(alignment: .firstTextBaseline, spacing: MagraSpace.m) {
                            Image(magra: point.icon)
                                .font(MagraType.cardTitle)
                                .foregroundStyle(.tint)
                                .frame(width: MagraLayout.minimumTapTarget)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: MagraSpace.xs) {
                                Text(point.title).font(MagraType.cardTitle)
                                Text(point.body).font(MagraType.insight).foregroundStyle(MagraColor.text2)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.horizontal, MagraSpace.screenPadding)
                .magraReadableColumn()
            }
            .safeAreaInset(edge: .bottom) {
                Button("Continue", action: finish)
                    .buttonStyle(MagraPrimaryButtonStyle())
                    .padding(.horizontal, MagraSpace.screenPadding)
                    .padding(.bottom, MagraSpace.sheetBottomPadding)
                    .magraReadableColumn()
            }

            Button("Skip", action: finish)
                .font(MagraType.bodyEmphasized)
                .padding(.horizontal, MagraSpace.l)
                .frame(minHeight: MagraLayout.minimumTapTarget)
                .buttonStyle(MagraPlainButtonStyle(pressedFill: false))
                .magraGlassControl()
                .padding(MagraSpace.screenPadding)
        }
        .background(MagraColor.ground)
        #if os(macOS)
        .frame(minWidth: MagraLayout.contentMaxWidth, minHeight: MagraLayout.contentMaxWidth)
        #endif
    }
}

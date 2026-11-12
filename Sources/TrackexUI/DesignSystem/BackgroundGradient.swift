// Source: teslatlas-service (app/Teslatlas/UI/DesignSystem/BackgroundGradient.swift), AGPL-3.0-only, lifted and made cross-platform.

import SwiftUI

/// The app background. There is one, and it is the same everywhere.
public struct BackgroundGradient: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        LinearGradient(
            colors: gradientColors,
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
    }

    private var gradientColors: [Color] {
        if colorScheme == .dark {
            return [
                Color(white: 0.045),
                Color(white: 0.010),
                TTUI.systemBackground
            ]
        }
        return [TTUI.groupedBackground, TTUI.groupedBackground]
    }
}

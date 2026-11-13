// Source: teslatlas-service (app/Teslatlas/UI/DesignSystem/BackgroundGradient.swift), AGPL-3.0-only, lifted and made cross-platform.

import SwiftUI

/// The app background. There is one, and it is the same everywhere: a flat
/// `surfaceBase` (the app is dark only, so there is no gradient to pick).
public struct BackgroundGradient: View {
    public init() {}

    public var body: some View {
        Color.surfaceBase
            .ignoresSafeArea()
    }
}

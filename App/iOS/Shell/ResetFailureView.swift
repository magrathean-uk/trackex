import TrackexUI
import SwiftUI

/// The failed reset: each step that did not finish, then its error code (domain and code, OSStatus for the
/// Keychain) in a small selectable line the owner can copy into a report.
struct ResetFailureView: View {
    let failures: [ResetTrackex.Failure]
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Trackex could not finish the reset", systemImage: "exclamationmark.triangle")
        } description: {
            Text(failures.map(\.step.rawValue).joined(separator: "\n"))
        } actions: {
            Button("Try Again", action: retry)
                .trackexSecondaryAction()
            Text(failures.map { "\($0.step): \($0.code)" }.joined(separator: "\n"))
                .font(MagraType.caption)
                .foregroundStyle(MagraColor.text2)
                .textSelection(.enabled)
                .accessibilityIdentifier("reset.failure.codes")
        }
    }
}

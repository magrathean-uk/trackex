import SwiftUI
import TrackexTracking
import TrackexUI

/// Under the tracking card while Background App Refresh is off for Trackex. Recording works without it, so it is no
/// stop; but iOS may then not start the app again after ending it, and the next trip waits until someone opens it.
struct BackgroundRefreshNote: View {
    let setting: BackgroundRefresh?

    static func isShown(_ setting: BackgroundRefresh?) -> Bool { setting == .denied || setting == .restricted }

    var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.m) {
            Text("Background App Refresh is off. Recording may not resume by itself.")
                .foregroundStyle(MagraColor.text2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings.backgroundRefresh")
            // Restricted by a profile or Screen Time: the switch is not the owner's to turn.
            if setting == .denied {
                Button("Open iPhone Settings") { PermissionRequester.openSystemSettings() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("settings.backgroundRefresh.open")
            }
        }
        .padding(.vertical, MagraSpace.xs)
    }
}

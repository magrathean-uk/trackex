import SwiftUI
import TrackexCore
import TrackexImport
import TrackexUI

/// The launch whose history did not open: what to do, and the error's code for a support request. For a damaged file,
/// which no retry opens, it also offers a new history beside it and Reset Trackex, each after a confirmation.
struct StoreFailureView: View {
    let failure: StoreOpenFailure
    let launcher: ShellLauncher
    @State private var confirmsNewHistory = false
    @State private var confirmsReset = false
    /// Why the damaged file could not be moved aside.
    @State private var moveFailure: String?

    var body: some View {
        ContentUnavailableView {
            Label(LaunchGateText.title, systemImage: "exclamationmark.triangle")
        } description: {
            Text(failure.isDamaged ? LaunchGateText.damagedDetail : LaunchGateText.detail)
        } actions: {
            Button(LaunchGateText.retry) { launcher.tryAgain() }.trackexSecondaryAction()
            if failure.isDamaged {
                Button("Start a New History") { confirmsNewHistory = true }
                    .trackexSecondaryAction()
                    .accessibilityIdentifier("launch.newHistory")
                Button("Reset Trackex", role: .destructive) { confirmsReset = true }
                    .trackexSecondaryAction(tint: MagraColor.danger)
                    .accessibilityIdentifier("launch.reset")
            }
            Text(moveFailure.map { "\(failure.code)\nThe file could not be moved: \($0)" } ?? failure.code)
                .font(MagraType.caption)
                .foregroundStyle(MagraColor.text2)
                .textSelection(.enabled)
                .accessibilityIdentifier("launch.failure.code")
        }
        .alert("Start a new history?", isPresented: $confirmsNewHistory) {
            Button("Start a New History") { moveFailure = launcher.startNewHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(LaunchGateText.newHistoryMessage)
        }
        .alert("Reset Trackex?", isPresented: $confirmsReset) {
            Button("Reset Trackex", role: .destructive) { launcher.resetTrackex() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ResetPreflight(phone: .unavailable).message)
        }
    }
}

/// What the window says when the services could not be built: true whether the cause is a phone that was
/// not unlocked since a restart or a full disk; a damaged store has words of its own.
enum LaunchGateText {
    static let title = "trackex could not open its data"
    static let detail = "If it keeps failing, free some storage or restart your iPhone."
    static let retry = "Try Again"
    static let updatingTitle = "Updating your history"
    static let updatingDetail = "Runs once after an update. Recording carries on."
    static let damagedDetail = "The history file on this iPhone is damaged. What your hub already has is safe there."
    static let newHistoryMessage = "The damaged file is moved aside and stays on this iPhone until you reset Trackex. Points "
        + "that have not reached your hub stay only in that file. Deletions your hub has not confirmed are not sent, so "
        + "check those days again. Your pairing is kept, and recording waits until your zones are back."
}

extension ShellLauncher {
    /// The owner's confirmed choice for a damaged file: it is moved aside and an empty store opened in its place. Nil
    /// when the open has started, else why the file could not be moved.
    func startNewHistory() -> String? {
        guard openFailure?.isDamaged == true, let folder = openWatch.folder else { return nil }
        // The new store has no zones until the Keychain copy is back. An earlier "Start without zones" was about
        // another store and must not let recording begin before that.
        for key in [ZoneImportGate.noZonesKey, ZoneImportGate.startWithoutZonesKey, ZoneImportGate.doneAddingZonesKey] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        do { try DamagedHistory.setAside(in: folder) } catch { return ResetLog.code(error) }
        build()
        return nil
    }
}

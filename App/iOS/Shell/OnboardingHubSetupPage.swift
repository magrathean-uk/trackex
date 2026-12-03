import SwiftUI
import TrackexUI

// Page 4 of first run (docs/design/DESIGN.md, "First run"): the hub is set up on a computer, not on the phone.
// Plain numbered steps, a "Send setup link" that shares the web guide to the computer, then the invitation.
// Nothing here is meant to be typed or copied on the phone, and nothing here talks to a hub.

/// Every word on page 4, in one place, so a wording change is one edit and a unit test can check it.
enum HubSetupCopy {
    /// One numbered step: what to do on the computer.
    struct Step: Identifiable, Equatable {
        let symbol: String
        let title: String
        let detail: String
        var id: String { title }
    }

    static let title = "Set up your hub on a computer"
    static let message = "Use a Mac or Linux computer on the same network as your iPhone."

    static let steps = [
        Step(
            symbol: "1.circle", title: "Install Trackex Hub",
            detail: "In Terminal on the computer, run pipx install trackex-hub. The setup guide also has a Mac app "
                + "and a Docker image."),
        Step(
            symbol: "2.circle", title: "Start it",
            detail: "Run trackex-hub setup. It starts the hub and shows a pairing QR code."),
        Step(
            symbol: "3.circle", title: "Scan the code",
            detail: "Keep the code on the computer's screen and tap My invitation is ready.")
    ]

    /// The setup guide on the web, sent to the computer from the share sheet.
    static let setupLink = URL(string: "https://magrathean.uk/solutions/trackex/hub")!
    static let sendLink = "Send setup link"
    static let sendLinkNote = "Open the guide on your computer: send it with AirDrop, Messages or Mail."
    static let shareSubject = "Set up Trackex Hub"

    static let primary = "My invitation is ready"
    static let secondary = "Set up later"

    /// Every string above, for the checks on dashes and on what the page asks of the phone.
    static var allText: [String] {
        [title, message, sendLink, sendLinkNote, shareSubject, primary, secondary]
            + steps.flatMap { [$0.title, $0.detail] }
    }
}

/// Page 4: set up the hub on a computer. Static; "Set up later" goes to the notification hand-off and then the
/// map with its Pair card.
struct OnboardingHubSetupPage: View {
    let onContinue: @MainActor () async -> Void
    let onSetUpLater: @MainActor () async -> Void

    init(onContinue: @escaping @MainActor () async -> Void, onSetUpLater: @escaping @MainActor () async -> Void) {
        self.onContinue = onContinue
        self.onSetUpLater = onSetUpLater
    }

    var body: some View {
        OnboardingPage(
            symbol: "desktopcomputer", title: HubSetupCopy.title, message: HubSetupCopy.message,
            primary: OnboardingAction(HubSetupCopy.primary, perform: onContinue),
            secondary: OnboardingAction(HubSetupCopy.secondary, perform: onSetUpLater)) {
                OnboardingFactGroup {
                    ForEach(HubSetupCopy.steps) { step in
                        OnboardingFactRow(symbol: step.symbol, title: step.title, detail: step.detail)
                    }
                }
                SendSetupLinkButton()
            }
    }
}

/// "Send setup link": the share sheet with the web guide, for AirDrop, Messages or Mail to the computer.
private struct SendSetupLinkButton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.xs) {
            ShareLink(item: HubSetupCopy.setupLink, subject: Text(HubSetupCopy.shareSubject)) {
                Label(HubSetupCopy.sendLink, systemImage: "square.and.arrow.up")
                    .font(MagraType.label)
                    .foregroundStyle(Color.trackexAccent)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: MagraLayout.minimumTapTarget)
                    .padding(.horizontal, MagraSpace.m)
                    .background(
                        Color.trackexAccent.opacity(MagraOpacity.medium),
                        in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("onboarding.hubsetup.sendLink")
            Text(HubSetupCopy.sendLinkNote)
                .font(TrackexType.footnote)
                .foregroundStyle(Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

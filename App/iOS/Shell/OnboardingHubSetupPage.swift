import SwiftUI
import TrackexUI
import UIKit

// Page 4 of first run (docs/design/DESIGN.md, "First run"; mockup `#setup` and `#guide`): two numbered steps
// with copyable instructions in code style, platform rows and a setup guide. Static: nothing here talks to
// a hub.

/// Every word and command on page 4 and its guide, in one place. These are written against what the hub does
/// today (`hub/src/cli.rs`: `serve`, `invite`, `--config`; a private `bind` address; the systemd unit in
/// `hub/packaging`). B7 ships `init`, `invite --qr`, the Mac app and the Debian package: it replaces
/// `start`, `invite`, `inviteNote` and `guide` here, and nothing else on the page changes.
enum HubSetupCopy {
    /// One platform's instruction: its name and the command to copy.
    struct Instruction: Identifiable, Equatable {
        let platform: String
        let command: String
        var id: String { platform }
    }

    /// One row of the setup guide.
    struct GuideRow: Identifiable, Equatable {
        let symbol: String
        let title: String
        let detail: String
        var id: String { title }
    }

    static let message = "Start on a computer on the same network as your iPhone."

    static let startTitle = "1. Install and start Trackex Hub"
    static let start = [
        Instruction(platform: "Mac", command: "trackex-hub --config config.toml serve"),
        Instruction(platform: "Linux", command: "sudo systemctl enable --now trackex-hub")
    ]

    static let inviteTitle = "2. Create an invitation"
    static let invite = [
        Instruction(platform: "Mac", command: "trackex-hub --config config.toml invite"),
        Instruction(platform: "Linux", command: "sudo -u trackex trackex-hub --config /etc/trackex-hub/config.toml invite")
    ]
    static let inviteNote = "The hub prints one line. You paste it on the next page. It works once and expires after an hour."

    static let guideTitle = "Hub setup guide"
    static let guideMessage = "Choose the install route for your computer."
    static let guide = [
        GuideRow(
            symbol: "server.rack", title: "macOS",
            detail: "Set bind in config.toml to this Mac's address on your network, then run the serve command in Terminal. "
                + "The hub records only while the Mac is awake."),
        GuideRow(
            symbol: "server.rack", title: "Linux",
            detail: "Install the program and its service file, set bind in /etc/trackex-hub/config.toml to the machine's "
                + "private address, then start the service."),
        GuideRow(
            symbol: "link", title: "Away from home",
            detail: "Start on your home network. To reach the hub elsewhere, put your iPhone and the hub on the same "
                + "private Tailscale or WireGuard network. Trackex has no relay.")
    ]
}

/// Page 4: install the hub and create an invitation. Static; "Set up later" goes to the notification hand-off
/// and then the map with its Pair card.
struct OnboardingHubSetupPage: View {
    let onContinue: @MainActor () async -> Void
    let onSetUpLater: @MainActor () async -> Void
    @State private var showingGuide = false

    init(onContinue: @escaping @MainActor () async -> Void, onSetUpLater: @escaping @MainActor () async -> Void) {
        self.onContinue = onContinue
        self.onSetUpLater = onSetUpLater
    }

    var body: some View {
        if showingGuide {
            guide
        } else {
            setup
        }
    }

    private var setup: some View {
        OnboardingPage(
            symbol: "server.rack", title: "Set up your hub", message: HubSetupCopy.message,
            primary: OnboardingAction("My invitation is ready", perform: onContinue),
            secondary: OnboardingAction("Set up later", perform: onSetUpLater)) {
                Text(HubSetupCopy.startTitle)
                    .font(TTType.cardTitle)
                    .foregroundStyle(Color.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                instructions(HubSetupCopy.start)
                OnboardingTextButton("Hub setup guide", identifier: "onboarding.hubsetup.guide") { showingGuide = true }
                Text(HubSetupCopy.inviteTitle)
                    .font(TTType.cardTitle)
                    .foregroundStyle(Color.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                instructions(HubSetupCopy.invite)
                Text(HubSetupCopy.inviteNote)
                    .font(TTType.footnote)
                    .foregroundStyle(Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
    }

    private var guide: some View {
        OnboardingPage(
            symbol: "doc", title: HubSetupCopy.guideTitle, message: HubSetupCopy.guideMessage,
            primary: OnboardingAction("Back to setup") { showingGuide = false },
            back: .action { showingGuide = false }) {
                OnboardingFactGroup {
                    ForEach(HubSetupCopy.guide) { row in
                        OnboardingFactRow(symbol: row.symbol, title: row.title, detail: row.detail)
                    }
                }
            }
    }

    private func instructions(_ items: [HubSetupCopy.Instruction]) -> some View {
        OnboardingFactGroup {
            ForEach(items) { item in
                InstructionRow(instruction: item)
            }
        }
    }
}

/// A platform name over its command in code style, with a Copy button. The command can also be selected.
private struct InstructionRow: View {
    let instruction: HubSetupCopy.Instruction

    var body: some View {
        HStack(spacing: TTSpace.m) {
            VStack(alignment: .leading, spacing: TTSpace.xs) {
                Text(instruction.platform)
                    .font(TTType.cardTitle)
                    .foregroundStyle(Color.textPrimary)
                Text(instruction.command)
                    .font(TTType.code)
                    .foregroundStyle(Color.textSecondary)
                    .textSelection(.enabled)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            CopyButton(text: instruction.command, label: "Copy \(instruction.platform) instruction")
        }
        .padding(TTSpace.m)
        .frame(minHeight: TTLayout.minimumTapTarget + TTSpace.m, alignment: .leading)
    }
}

/// "Copy", then "Copied" for a moment. The pasteboard gets the text unchanged.
private struct CopyButton: View {
    let text: String
    let label: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            copied = true
        } label: {
            Text(copied ? "Copied" : "Copy")
                .font(TTType.footnote)
                .foregroundStyle(Color.textPrimary)
                .frame(minWidth: TTLayout.minimumTapTarget + TTSpace.l, minHeight: TTLayout.minimumTapTarget)
                .background(Color.surfaceControl, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? "Copied" : label)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }
}

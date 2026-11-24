import SwiftUI
import TrackexUI

/// Settings > Stop alerts: what the alert does, the system permission, and the one action that fits it.
/// There is no second, in-app switch.
struct StopAlertsScreen: View {
    let model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TTSpace.m) {
                StatusGroup(notes: [
                    "When trackex sees you moving while it is not recording, it sends one alert, "
                        + "\"Tracking is off\" or \"Tracking has stopped\", so you can turn it back on."
                ]) {
                    StatusValueRow(title: "Notifications", value: StopAlertsText.value(model.notificationAnswer))
                }
                action
            }
            .padding(.horizontal, TTSpace.l)
            .padding(.vertical, TTSpace.m)
        }
        .background(Color.surfaceBase)
        .navigationTitle("Stop alerts")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("settings.stopAlertsDetail")
        .task { await model.refreshNotificationAnswer() }
    }

    @ViewBuilder private var action: some View {
        switch model.notificationAnswer {
        case .notAsked?:
            Button("Allow alerts") {
                Task {
                    _ = await model.permissions.requestNotifications()
                    await model.refreshNotificationAnswer()
                }
            }
            .buttonStyle(CapsuleButtonStyle(kind: .control, height: TTLayout.minimumTapTarget))
            .accessibilityIdentifier("settings.allowAlerts")
        case .refused?:
            Button("Open Settings") { PermissionRequester.openSystemSettings() }
                .buttonStyle(CapsuleButtonStyle(kind: .control, height: TTLayout.minimumTapTarget))
                .accessibilityIdentifier("sync.openSettings")
        default:
            EmptyView()
        }
    }
}

/// Settings > About the map (`settings.speedLegend`): the route speed key and what colour and brightness mean.
struct AboutMapScreen: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TTSpace.m) {
                VStack(alignment: .leading, spacing: TTSpace.m) {
                    Text("Route speed")
                        .font(TTType.cardTitle)
                        .foregroundStyle(Color.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                    MapSpeedLegend()
                    Text("Colour shows the average speed of each stretch. Amber means no speed was recorded. "
                        + "Brighter routes have more visits.")
                        .font(TTType.footnote)
                        .foregroundStyle(Color.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(TTSpace.l)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings.speedLegend")
            }
            .padding(.horizontal, TTSpace.l)
            .padding(.vertical, TTSpace.m)
        }
        .background(Color.surfaceBase)
        .navigationTitle("About the map")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Settings > Licences: the bundled NOTICE, LICENSE and LICENSES texts, read offline.
struct LicencesScreen: View {
    private struct Document: Identifiable, Hashable {
        let name: String
        let url: URL
        var id: String { name }
    }

    private var documents: [Document] {
        var result: [Document] = []
        for name in ["NOTICE", "LICENSE"] {
            if let url = Bundle.main.url(forResource: name, withExtension: nil) {
                result.append(Document(name: name, url: url))
            }
        }
        let folder = Bundle.main.url(forResource: "LICENSES", withExtension: nil)
        let files = folder.flatMap { try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
        for url in (files ?? []).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            result.append(Document(name: url.deletingPathExtension().lastPathComponent, url: url))
        }
        return result
    }

    var body: some View {
        ScrollView {
            SettingsSection("Licences") {
                let documents = documents
                if documents.isEmpty {
                    Text("No licence texts are bundled with this build.")
                        .font(TTType.footnote)
                        .foregroundStyle(Color.textSecondary)
                        .padding(TTSpace.m)
                }
                ForEach(Array(documents.enumerated()), id: \.element.id) { index, document in
                    if index > 0 { StatusDivider() }
                    NavigationLink {
                        LicenceText(document.name, url: document.url)
                    } label: {
                        Text(document.name)
                            .font(TTType.rowTitle)
                            .foregroundStyle(Color.textPrimary)
                            .frame(maxWidth: .infinity, minHeight: TTLayout.minimumTapTarget, alignment: .leading)
                            .padding(.horizontal, TTSpace.m)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, TTSpace.l)
            .padding(.vertical, TTSpace.m)
        }
        .background(Color.surfaceBase)
        .navigationTitle("Licences")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("settings.licencesDetail")
    }
}

private struct LicenceText: View {
    let name: String
    let text: String

    init(_ name: String, url: URL) {
        self.name = name
        text = (try? String(contentsOf: url, encoding: .utf8)) ?? "This text could not be read."
    }

    var body: some View {
        ScrollView {
            Text(text)
                .font(TTType.footnote)
                .foregroundStyle(Color.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(TTSpace.l)
        }
        .background(Color.surfaceBase)
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

import MagraUI
import SwiftUI

/// Settings in the platform's idiom: a grouped form with system tile icons. The system hues used here
/// never enter charts or status.
struct SettingsScreen: View {
    let title: String
    @AppStorage("magra.onboarded") private var onboarded = false
    @AppStorage("magra.weeklySummary") private var weeklySummary = true
    @AppStorage("magra.period") private var period = "8 weeks"

    var body: some View {
        Form {
            Section {
                LabeledContent { Text("Hartley Pryce LLP") } label: { tile("Organisation", system: "building.2", fill: .blue) }
                LabeledContent { Text("account@hartleypryce.example").lineLimit(nil) } label: {
                    tile("Signed in as", system: "person.crop.circle", fill: .gray)
                }
            }
            Section {
                Toggle(isOn: $weeklySummary) { tile("Weekly Summary", system: "bell.badge", fill: .red) }
                Picker(selection: $period) {
                    ForEach(["4 weeks", "8 weeks", "12 months"], id: \.self) { Text($0) }
                } label: { tile("Insight Period", system: "calendar", fill: .orange) }
            } footer: {
                Text("The weekly summary arrives on Monday mornings with the past week's findings.")
            }
            Section {
                Button { onboarded = false } label: { tile("Show Introduction Again", system: "sparkles", fill: .purple) }
                    .disabled(!MagraConfig.showsOnboarding)
                LabeledContent { Text(version).monospacedDigit() } label: { tile("Version", system: "info.circle", fill: .gray) }
            } footer: {
                Text("\(MagraConfig.name), built on magra-v1.")
            }
        }
        .formStyle(.grouped)
        .magraLargeTitle(title)
    }

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    /// A Settings row label: a white symbol on a system-coloured tile, then the title.
    private func tile(_ title: String, system: String, fill: Color) -> some View {
        Label {
            Text(title).foregroundStyle(MagraColor.text)
        } icon: {
            Image(systemName: system)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: MagraLayout.settingsTile, height: MagraLayout.settingsTile)
                .background(fill, in: RoundedRectangle(cornerRadius: MagraRadius.settingsTile, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}

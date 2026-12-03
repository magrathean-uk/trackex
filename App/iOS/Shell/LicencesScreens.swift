// Source: teslatlas-service (app/Tesatlas/Features/Settings/ThirdPartyLegalDocumentsPage.swift), AGPL-3.0-only,
// adapted: an intro card above the document rows, a searchable inventory with a licence-family filter and a
// per-package page, prose reflowed in body text (docs/design/DESIGN.md, "Licences").
import SwiftUI
import TrackexUI

/// A page below Settings > Licences, pushed on the Settings stack.
enum LicencesPage: Hashable {
    case trackexLicence
    case components
    case component(ThirdPartySoftwareComponent)
    case notices
}

/// Settings > Licences: Trackex's licence card, then "Trackex licence", "Open-source components" and
/// "Notices and attribution". Everything is bundled and read offline.
struct LicencesScreen: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MagraSpace.l) {
                intro
                SettingsSection("Licence documents") {
                    LicencesRow(
                        symbol: "doc", title: "Trackex licence", subtitle: "Full licence text",
                        page: .trackexLicence, identifier: "licences.trackexLicence")
                    SettingsDivider()
                    LicencesRow(
                        symbol: "number", title: "Open-source components", subtitle: "Packages included in the app",
                        page: .components, identifier: "licences.components")
                    SettingsDivider()
                    LicencesRow(
                        symbol: "doc", title: "Notices and attribution", subtitle: "Credits and retained notices",
                        page: .notices, identifier: "licences.notices")
                }
            }
            .padding(.horizontal, MagraSpace.l)
            .padding(.vertical, MagraSpace.m)
        }
        .background(Color.surfaceBase)
        .navigationTitle("Licences")
        .navigationBarTitleDisplayMode(.large)
        .accessibilityIdentifier("settings.licencesDetail")
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: MagraSpace.m) {
            Image(systemName: "doc")
                .font(MagraType.cardTitle)
                .foregroundStyle(Color.trackexAccent)
                .frame(width: LicencesLayout.heroTile, height: LicencesLayout.heroTile)
                .background(
                    Color.trackexAccent.opacity(TrackexOpacity.light),
                    in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: MagraSpace.xs) {
                Text("Trackex")
                    .font(MagraType.section)
                    .foregroundStyle(Color.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(TrackexLegal.licenceTitle)
                    .font(TrackexType.rowTitle)
                    .foregroundStyle(Color.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(TrackexLegal.spdx)
                .font(MagraType.code)
                .foregroundStyle(Color.textSecondary)
                .textSelection(.enabled)
            Text(TrackexLegal.copyrightLine)
                .font(TrackexType.footnote)
                .foregroundStyle(Color.textSecondary)
            Button("Source code") { openURL(TrackexLegal.sourceCodeURL) }
                .font(MagraType.label)
                .foregroundStyle(Color.trackexAccent)
                .frame(minHeight: MagraLayout.minimumTapTarget, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityHint("Writes an email asking for the source code")
                .accessibilityIdentifier("licences.sourceCode")
        }
        .padding(MagraSpace.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .licencesCard()
    }
}

/// A Licences destination row: glyph, title over subtitle, chevron; the whole row pushes its page.
private struct LicencesRow: View {
    let symbol: String
    let title: String
    let subtitle: String
    let page: LicencesPage
    let identifier: String

    var body: some View {
        NavigationLink(value: SettingsPage.licence(page)) {
            HStack(spacing: MagraSpace.m) {
                Image(systemName: symbol)
                    .font(MagraType.body)
                    .foregroundStyle(Color.trackexAccent)
                    .frame(width: TrackexLayout.settingsIconColumn)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(TrackexType.rowTitle).foregroundStyle(Color.textPrimary)
                    Text(subtitle).font(TrackexType.footnote).foregroundStyle(Color.textSecondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(TrackexType.caption)
                    .foregroundStyle(Color.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, MagraSpace.m)
            .padding(.vertical, MagraSpace.s)
            .frame(maxWidth: .infinity, minHeight: TrackexLayout.settingsRowMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }
}

/// The pages below Licences, by route.
struct LicencesDestination: View {
    let page: LicencesPage

    var body: some View {
        switch page {
        case .trackexLicence:
            LegalTextScreen(title: "Trackex licence", parts: [.init(heading: nil, document: .trackexLicence, style: .prose)])
        case .components:
            ComponentsScreen()
        case let .component(component):
            ComponentScreen(component: component)
        case .notices:
            LegalTextScreen(title: "Notices and attribution", parts: [
                .init(heading: "Trackex", document: .attribution, style: .exact),
                .init(heading: "Open-source components", document: .notices, style: .exact)
            ])
        }
    }
}

// MARK: Text reader

/// A bundled text read off the main actor and shown block by block in a lazy stack, selectable.
private struct LegalTextScreen: View {
    struct Part: Hashable {
        let heading: String?
        let document: ThirdPartyLegalDocument
        let style: ThirdPartyLegalTextStyle
    }

    private struct Loaded: Equatable {
        let part: Part
        let result: ThirdPartyLegalTextLoadResult
    }

    let title: String
    let parts: [Part]
    /// nil while loading; kept across a push and Back so the page does not read the files again.
    @State private var loaded: [Loaded]?
    @State private var attempt = 0

    var body: some View {
        Group {
            if let loaded {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: MagraSpace.m) {
                        ForEach(loaded, id: \.part) { item in section(item) }
                    }
                    .textSelection(.enabled)
                    .padding(.horizontal, MagraSpace.l)
                    .padding(.vertical, MagraSpace.m)
                }
                .accessibilityIdentifier("licences.text")
            } else {
                LicencesStatus(text: "Loading")
            }
        }
        .background(Color.surfaceBase)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: attempt) {
            guard loaded == nil else { return }
            var results: [Loaded] = []
            for part in parts {
                let result = await ThirdPartyLegalDocuments.loadTextInBackground(part.document, style: part.style)
                results.append(Loaded(part: part, result: result))
            }
            guard !Task.isCancelled else { return }
            loaded = results
        }
    }

    @ViewBuilder private func section(_ item: Loaded) -> some View {
        if let heading = item.part.heading {
            Text(heading)
                .font(MagraType.section)
                .foregroundStyle(Color.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, MagraSpace.s)
        }
        switch item.result {
        case let .content(blocks):
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                Text(verbatim: block)
                    .font(item.part.style == .prose ? TrackexType.rowTitle : MagraType.code)
                    .foregroundStyle(Color.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case let .unavailable(message):
            LicencesUnavailable(title: "Text unavailable", message: message) {
                loaded = nil
                attempt += 1
            }
        }
    }
}

// MARK: Parts

enum LicencesText {
    /// "Version 7.9.0 · MIT".
    static func versionLine(_ component: ThirdPartySoftwareComponent) -> String {
        "Version \(component.version) \u{00B7} \(component.licenceName)"
    }

    /// "MIT licence"; a component without licence data says where its licence is.
    static func licenceHeading(_ component: ThirdPartySoftwareComponent) -> String {
        component.licenceText == nil ? "Licence" : "\(component.licenceName) licence"
    }
}

private enum LicencesLayout {
    /// The intro card's document tile.
    static let heroTile: CGFloat = MagraLayout.minimumTapTarget + MagraSpace.m
}

/// A read in progress, centred, announced as a status.
private struct LicencesStatus: View {
    let text: String

    var body: some View {
        Text(text)
            .font(MagraType.label)
            .foregroundStyle(Color.textSecondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("licences.loading")
    }
}

/// A bundled file that could not be read, with Try again. Back stays available.
struct LicencesUnavailable: View {
    let title: String
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.s) {
            Text(title).font(MagraType.cardTitle).foregroundStyle(Color.textPrimary)
            Text(message).font(MagraType.label).foregroundStyle(Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Try again", action: retry)
                .font(MagraType.label)
                .foregroundStyle(Color.trackexAccent)
                .frame(minHeight: MagraLayout.minimumTapTarget, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityIdentifier("licences.retry")
        }
        .padding(MagraSpace.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .licencesCard()
        .accessibilityIdentifier("licences.unavailable")
    }
}

extension View {
    /// The raised, hairline-bordered surface of a Settings group, without its heading.
    func licencesCard() -> some View {
        background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous)
                    .strokeBorder(Color.hairline, lineWidth: 0.5))
    }
}

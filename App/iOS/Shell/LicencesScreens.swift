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
            VStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
                intro
                SettingsSection("Licence documents") {
                    LicencesRow(
                        title: "Trackex licence", subtitle: "Full licence text",
                        page: .trackexLicence, identifier: "licences.trackexLicence")
                    SettingsDivider()
                    LicencesRow(
                        title: "Open-source components", subtitle: "Packages included in the app",
                        page: .components, identifier: "licences.components")
                    SettingsDivider()
                    LicencesRow(
                        title: "Notices and attribution", subtitle: "Credits and retained notices",
                        page: .notices, identifier: "licences.notices")
                }
            }
            .magraTabPage()
        }
        .background(MagraColor.ground)
        .navigationTitle("Licences")
        .navigationBarTitleDisplayMode(.large)
        .accessibilityIdentifier("settings.licencesDetail")
    }

    private var intro: some View {
        MagraCard {
            VStack(alignment: .leading, spacing: MagraSpace.m) {
                Image(magra: .fileText)
                    .font(MagraType.cardTitle)
                    .foregroundStyle(.tint)
                    .frame(width: LicencesLayout.heroTile, height: LicencesLayout.heroTile)
                    .background(
                        Color.accentColor.opacity(MagraOpacity.tint),
                        in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: MagraSpace.xs) {
                    Text("Trackex")
                        .font(MagraType.section)
                        .foregroundStyle(MagraColor.text)
                        .accessibilityAddTraits(.isHeader)
                    Text(TrackexLegal.licenceTitle)
                        .font(MagraType.bodyEmphasized)
                        .foregroundStyle(MagraColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(TrackexLegal.spdx)
                    .font(MagraType.code)
                    .foregroundStyle(MagraColor.text2)
                    .textSelection(.enabled)
                Text(TrackexLegal.copyrightLine)
                    .font(MagraType.footnote)
                    .foregroundStyle(MagraColor.text2)
                Button("Source Code") { openURL(TrackexLegal.sourceCodeURL) }
                    .buttonStyle(MagraSecondaryButtonStyle())
                    .accessibilityHint("Writes an email asking for the source code")
                    .accessibilityIdentifier("licences.sourceCode")
            }
        }
    }
}

/// A Licences destination row: title over subtitle, chevron; the whole row pushes its page.
private struct LicencesRow: View {
    let title: String
    let subtitle: String
    let page: LicencesPage
    let identifier: String

    var body: some View {
        NavigationLink(value: SettingsPage.licence(page)) {
            MagraRow(title, subtitle: subtitle, showsChevron: true)
                .padding(.horizontal, MagraSpace.cardPadding)
        }
        .buttonStyle(MagraPlainButtonStyle())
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
                    .magraTabPage()
                }
                .accessibilityIdentifier("licences.text")
            } else {
                LicencesStatus()
            }
        }
        .background(MagraColor.ground)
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
                .foregroundStyle(MagraColor.text)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, MagraSpace.s)
        }
        switch item.result {
        case let .content(blocks):
            MagraCard {
                LazyVStack(alignment: .leading, spacing: MagraSpace.m) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                        Text(verbatim: block)
                            .font(item.part.style == .prose ? MagraType.body : MagraType.code)
                            .foregroundStyle(MagraColor.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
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

enum LicencesLayout {
    /// The intro card's document tile.
    static let heroTile: CGFloat = MagraLayout.minimumTapTarget + MagraSpace.m
    /// The skeleton shown while a bundled list or text is read.
    static let skeletonHeight: CGFloat = 120
}

/// A read in progress: the kit's skeleton, announced as loading.
private struct LicencesStatus: View {
    var body: some View {
        MagraLoadingSwap(isLoading: true, height: LicencesLayout.skeletonHeight) { EmptyView() }
            .magraTabPage()
            .frame(maxHeight: .infinity, alignment: .top)
            .accessibilityIdentifier("licences.loading")
    }
}

/// A bundled file that could not be read, with Try Again. Back stays available. The kit's failed-read card,
/// kept as its own view so the retry button keeps its identifier.
struct LicencesUnavailable: View {
    let title: String
    let message: String
    let retry: () -> Void

    var body: some View {
        MagraCard {
            VStack(alignment: .leading, spacing: MagraSpace.s) {
                Label(title, magra: .triangleAlert).font(MagraType.cardTitle).foregroundStyle(MagraColor.danger)
                Text(message).font(MagraType.body).foregroundStyle(MagraColor.text2)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try Again", action: retry)
                    .buttonStyle(MagraSecondaryButtonStyle(tint: .danger))
                    .padding(.top, MagraSpace.xs)
                    .accessibilityIdentifier("licences.retry")
            }
        }
        .accessibilityIdentifier("licences.unavailable")
    }
}

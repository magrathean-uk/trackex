// Source: teslatlas-service (app/Tesatlas/Features/Settings/ThirdPartyLegalDocumentsPage.swift), AGPL-3.0-only,
// adapted: plain text rows with no icons, the Trackex licence and NOTICE beside the notices, a page per package
// with its own licence text (docs/design/DESIGN.md, "Licences").
import SwiftUI
import TrackexUI

/// A page below Settings > Licences, pushed on the Settings stack.
enum LicencesPage: Hashable {
    case trackexLicence
    case components
    case component(ThirdPartySoftwareComponent)
    case notices
}

/// Settings > Licences: three text rows, "Trackex licence", "Open-source components" and "Notices and
/// attribution". Everything is bundled and read offline.
struct LicencesScreen: View {
    var body: some View {
        ScrollView {
            SettingsSection("") {
                LicencesRow(
                    title: "Trackex licence", subtitle: TrackexLegal.spdx,
                    page: .trackexLicence, identifier: "licences.trackexLicence")
                SettingsDivider()
                LicencesRow(
                    title: "Open-source components", subtitle: nil,
                    page: .components, identifier: "licences.components")
                SettingsDivider()
                LicencesRow(
                    title: "Notices and attribution", subtitle: nil,
                    page: .notices, identifier: "licences.notices")
            }
            .magraTabPage()
        }
        .background(MagraColor.ground)
        .navigationTitle("Licences")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("settings.licencesDetail")
    }
}

/// A Licences row: title, optional subtitle, chevron; the whole row pushes its page.
private struct LicencesRow: View {
    let title: String
    let subtitle: String?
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
            LegalTextScreen(title: "Trackex licence", parts: [.init(document: .trackexLicence, style: .prose)])
        case .components:
            ComponentsScreen()
        case let .component(component):
            ComponentScreen(component: component)
        case .notices:
            LegalTextScreen(title: "Notices and attribution", parts: [
                .init(document: .attribution, style: .exact),
                .init(document: .notices, style: .notices)
            ])
        }
    }
}

// MARK: Text reader

/// Bundled texts read off the main actor and shown plainly, block by block in a lazy stack, selectable. Each file
/// opens with its own title, so the parts are only separated by a hairline.
private struct LegalTextScreen: View {
    typealias Part = LegalTextPart

    private struct Loaded: Equatable {
        let part: Part
        let result: LegalTextLoadResult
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
                        ForEach(Array(loaded.enumerated()), id: \.element.part) { index, item in
                            if index > 0 { SettingsDivider().padding(.vertical, MagraSpace.s) }
                            // One stack per part: block offsets repeat across parts, so the
                            // lazy stack must not flatten the parts' blocks into one list.
                            VStack(alignment: .leading, spacing: MagraSpace.m) {
                                section(item)
                            }
                        }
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
                let result = await LegalTextReader.load(part)
                results.append(Loaded(part: part, result: result))
            }
            guard !Task.isCancelled else { return }
            loaded = results
        }
    }

    @ViewBuilder private func section(_ item: Loaded) -> some View {
        switch item.result {
        case let .content(blocks):
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                LegalBlockView(block: block)
            }
        case let .unavailable(message):
            LicencesUnavailable(title: "Text unavailable", message: message) {
                loaded = nil
                attempt += 1
            }
        }
    }
}

/// One reader block: titles and headings as headers, rows and prose in body text, exact text in monospace.
private struct LegalBlockView: View {
    let block: LegalBlock

    var body: some View {
        switch block {
        case let .title(text):
            styled(text, MagraType.section).accessibilityAddTraits(.isHeader)
        case let .heading(text):
            styled(text, MagraType.cardTitle).accessibilityAddTraits(.isHeader).padding(.top, MagraSpace.s)
        case let .text(text), let .prose(text):
            styled(text, MagraType.body)
        case let .exact(text):
            styled(text, MagraType.code)
        }
    }

    private func styled(_ text: String, _ font: Font) -> some View {
        Text(verbatim: text)
            .font(font)
            .foregroundStyle(MagraColor.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: Components

/// The app's open-source packages, a text row each, alphabetical.
struct ComponentsScreen: View {
    private enum Load: Equatable {
        case loading
        case loaded([ThirdPartySoftwareComponent])
        case unavailable(String)
    }

    @State private var load = Load.loading
    @State private var attempt = 0

    var body: some View {
        ScrollView {
            Group {
                switch load {
                case .loading:
                    MagraLoadingSwap(isLoading: true, height: LicencesLayout.skeletonHeight) { EmptyView() }
                        .accessibilityIdentifier("licences.loading")
                case let .unavailable(message):
                    LicencesUnavailable(title: "Components unavailable", message: message) {
                        load = .loading
                        attempt += 1
                    }
                case let .loaded(components):
                    SettingsSection("") {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(components.enumerated()), id: \.element.id) { index, component in
                                if index > 0 { SettingsDivider() }
                                row(component)
                            }
                        }
                    }
                }
            }
            .magraTabPage()
        }
        .background(MagraColor.ground)
        .navigationTitle("Open-source components")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("licences.componentsList")
        .task(id: attempt) {
            guard load == .loading else { return }
            let result = await ThirdPartyLegalDocuments.loadSoftwareInventoryInBackground()
            guard !Task.isCancelled else { return }
            switch result {
            case let .content(components): load = .loaded(components)
            case let .unavailable(message): load = .unavailable(message)
            }
        }
    }

    private func row(_ component: ThirdPartySoftwareComponent) -> some View {
        NavigationLink(value: SettingsPage.licence(.component(component))) {
            MagraRow(component.name, subtitle: LicencesText.versionLine(component), showsChevron: true)
                .padding(.horizontal, MagraSpace.cardPadding)
        }
        .buttonStyle(MagraPlainButtonStyle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("licences.component.\(component.name)")
    }
}

/// One package: version and SPDX, its repository, and its own licence text with its copyright, plainly.
struct ComponentScreen: View {
    let component: ThirdPartySoftwareComponent
    /// A package licence is a few kilobytes, already in memory with the inventory: shaped once, here.
    private let paragraphs: [String]
    @Environment(\.openURL) private var openURL

    init(component: ThirdPartySoftwareComponent) {
        self.component = component
        paragraphs = component.licenceText.map(ThirdPartyLegalDocuments.paragraphs) ?? []
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MagraSpace.m) {
                Text(LicencesText.versionLine(component))
                    .font(MagraType.label)
                    .foregroundStyle(MagraColor.text2)
                if let url = component.sourceURL {
                    SettingsSection("") {
                        Button { openURL(url) } label: {
                            MagraRow("Repository", subtitle: component.repositoryName ?? url.absoluteString, showsChevron: true)
                                .padding(.horizontal, MagraSpace.cardPadding)
                        }
                        .buttonStyle(MagraPlainButtonStyle())
                        .accessibilityHint("Opens the repository in Safari")
                        .accessibilityIdentifier("licences.repository")
                    }
                }
                licenceText
            }
            .textSelection(.enabled)
            .magraTabPage()
        }
        .background(MagraColor.ground)
        .navigationTitle(component.name)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("licences.componentDetail")
    }

    @ViewBuilder private var licenceText: some View {
        if paragraphs.isEmpty {
            Text("This package's licence is in Notices and attribution.")
                .font(MagraType.body)
                .foregroundStyle(MagraColor.text2)
        } else {
            ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                Text(verbatim: paragraph)
                    .font(MagraType.body)
                    .foregroundStyle(MagraColor.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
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
}

enum LicencesLayout {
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

/// A bundled file that could not be read, in words, with Try Again. Back stays available.
struct LicencesUnavailable: View {
    let title: String
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.s) {
            Text(title).font(MagraType.bodyEmphasized).foregroundStyle(MagraColor.danger)
            Text(message).font(MagraType.body).foregroundStyle(MagraColor.text2)
                .fixedSize(horizontal: false, vertical: true)
            Button("Try Again", action: retry)
                .buttonStyle(MagraSecondaryButtonStyle(tint: .danger))
                .padding(.top, MagraSpace.xs)
                .accessibilityIdentifier("licences.retry")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("licences.unavailable")
    }
}

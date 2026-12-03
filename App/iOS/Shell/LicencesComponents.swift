// The Licences inventory and package pages (docs/design/DESIGN.md, "Licences"); the landing page, text reader
// and shared parts are in LicencesScreens.swift.
import SwiftUI
import TrackexUI

// MARK: Components

/// The app's open-source packages: search, a licence-family filter, and a row per package. Query, filter and
/// scroll survive opening a package and coming back.
struct ComponentsScreen: View {
    private enum Load: Equatable {
        case loading
        case loaded([ThirdPartySoftwareComponent])
        case unavailable(String)
    }

    @State private var load = Load.loading
    @State private var attempt = 0
    @State private var search = ""
    @State private var family: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MagraSpace.m) {
                switch load {
                case .loading:
                    Text("Loading components")
                        .font(MagraType.label)
                        .foregroundStyle(Color.textSecondary)
                        .accessibilityIdentifier("licences.loading")
                case let .unavailable(message):
                    LicencesUnavailable(title: "Inventory unavailable", message: message) {
                        load = .loading
                        attempt += 1
                    }
                case let .loaded(components):
                    searchField
                    filters(ThirdPartyLegalDocuments.licenceFamilies(in: components))
                    list(ThirdPartyLegalDocuments.filter(components, search: search, family: family))
                }
            }
            .padding(.horizontal, MagraSpace.l)
            .padding(.vertical, MagraSpace.m)
        }
        .background(Color.surfaceBase)
        .navigationTitle("Open-source components")
        .navigationBarTitleDisplayMode(.large)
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

    private var searchField: some View {
        TextField("Find a component", text: $search)
            .font(TrackexType.rowTitle)
            .foregroundStyle(Color.textPrimary)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.search)
            .padding(.horizontal, MagraSpace.m)
            .frame(minHeight: MagraLayout.minimumTapTarget)
            .licencesCard()
            .accessibilityIdentifier("licences.search")
    }

    private func filters(_ families: [String]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: MagraSpace.s) {
                chip("All", selected: family == nil) { family = nil }
                ForEach(families, id: \.self) { name in
                    chip(name, selected: family == name) { family = name }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Licence family")
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(MagraType.label)
                .foregroundStyle(selected ? Color.onFill : Color.textPrimary)
                .padding(.horizontal, MagraSpace.m)
                .padding(.vertical, MagraSpace.xs)
                .background(selected ? Color.trackexAccent : Color.surfaceControl, in: Capsule())
                .frame(minHeight: MagraLayout.minimumTapTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("licences.filter.\(title)")
    }

    @ViewBuilder private func list(_ components: [ThirdPartySoftwareComponent]) -> some View {
        if components.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("No matching components").font(TrackexType.rowTitle).foregroundStyle(Color.textPrimary)
                Text("Try another name or clear the search.").font(TrackexType.footnote).foregroundStyle(Color.textSecondary)
            }
            .padding(MagraSpace.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .licencesCard()
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("licences.noMatch")
        } else {
            LazyVStack(spacing: 0) {
                ForEach(Array(components.enumerated()), id: \.element.id) { index, component in
                    if index > 0 { SettingsDivider() }
                    componentRow(component)
                }
            }
            .licencesCard()
        }
    }

    private func componentRow(_ component: ThirdPartySoftwareComponent) -> some View {
        NavigationLink(value: SettingsPage.licence(.component(component))) {
            HStack(spacing: MagraSpace.m) {
                Image(systemName: "doc")
                    .font(MagraType.body)
                    .foregroundStyle(Color.trackexAccent)
                    .frame(width: TrackexLayout.settingsIconColumn)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(component.name).font(TrackexType.rowTitle).foregroundStyle(Color.textPrimary)
                    Text(LicencesText.versionLine(component)).font(TrackexType.footnote).foregroundStyle(Color.textSecondary)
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
        .accessibilityIdentifier("licences.component.\(component.name)")
    }
}

/// One package: version and SPDX, its repository, and its own licence text with its copyright.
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
                    .foregroundStyle(Color.textSecondary)
                if let url = component.sourceURL {
                    repository(url)
                }
                Text(LicencesText.licenceHeading(component))
                    .font(MagraType.section)
                    .foregroundStyle(Color.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, MagraSpace.s)
                if paragraphs.isEmpty {
                    Text("This package's licence is in Notices and attribution.")
                        .font(TrackexType.footnote)
                        .foregroundStyle(Color.textSecondary)
                }
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                    let isCopyright = paragraph.hasPrefix("Copyright")
                    Text(verbatim: paragraph)
                        .font(isCopyright ? TrackexType.footnote : TrackexType.rowTitle)
                        .foregroundStyle(isCopyright ? Color.textSecondary : Color.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .textSelection(.enabled)
            .padding(.horizontal, MagraSpace.l)
            .padding(.vertical, MagraSpace.m)
        }
        .background(Color.surfaceBase)
        .navigationTitle(component.name)
        .navigationBarTitleDisplayMode(.large)
        .accessibilityIdentifier("licences.componentDetail")
    }

    private func repository(_ url: URL) -> some View {
        Button { openURL(url) } label: {
            HStack(spacing: MagraSpace.m) {
                Image(systemName: "link")
                    .font(MagraType.body)
                    .foregroundStyle(Color.trackexAccent)
                    .frame(width: TrackexLayout.settingsIconColumn)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Repository").font(TrackexType.rowTitle).foregroundStyle(Color.textPrimary)
                    Text(component.repositoryName ?? url.absoluteString)
                        .font(TrackexType.footnote)
                        .foregroundStyle(Color.textSecondary)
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
        .licencesCard()
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the repository in Safari")
        .accessibilityIdentifier("licences.repository")
    }
}

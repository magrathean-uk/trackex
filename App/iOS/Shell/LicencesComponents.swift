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
                    MagraLoadingSwap(isLoading: true, height: LicencesLayout.skeletonHeight) { EmptyView() }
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
            .magraTabPage()
        }
        .background(MagraColor.ground)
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
        MagraCard(padding: 0) {
            TextField("Find a component", text: $search)
                .font(MagraType.body)
                .foregroundStyle(MagraColor.text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .padding(.horizontal, MagraSpace.cardPadding)
                .frame(minHeight: MagraLayout.minimumTapTarget)
                .accessibilityIdentifier("licences.search")
        }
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
                .foregroundStyle(selected ? MagraColor.text : MagraColor.text2)
                .padding(.horizontal, MagraSpace.m)
                .frame(minHeight: MagraLayout.minimumTapTarget)
        }
        .buttonStyle(LicenceChipStyle(isSelected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("licences.filter.\(title)")
    }

    @ViewBuilder private func list(_ components: [ThirdPartySoftwareComponent]) -> some View {
        if components.isEmpty {
            MagraCard {
                VStack(alignment: .leading, spacing: MagraSpace.stack) {
                    Text("No matching components").font(MagraType.bodyEmphasized).foregroundStyle(MagraColor.text)
                    Text("Try another name or clear the search.").font(MagraType.caption).foregroundStyle(MagraColor.text2)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("licences.noMatch")
        } else {
            MagraCard(padding: 0) {
                LazyVStack(spacing: 0) {
                    ForEach(Array(components.enumerated()), id: \.element.id) { index, component in
                        if index > 0 { SettingsDivider() }
                        componentRow(component)
                    }
                }
            }
        }
    }

    private func componentRow(_ component: ThirdPartySoftwareComponent) -> some View {
        NavigationLink(value: SettingsPage.licence(.component(component))) {
            MagraRow(component.name, subtitle: LicencesText.versionLine(component), showsChevron: true)
                .padding(.horizontal, MagraSpace.cardPadding)
        }
        .buttonStyle(MagraPlainButtonStyle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("licences.component.\(component.name)")
    }
}

/// A licence-family filter chip: the card fill with a hairline, the accent border when selected; pressed, the
/// well. Nothing fades.
private struct LicenceChipStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous)
        let border: AnyShapeStyle = isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(MagraColor.hairline)
        configuration.label
            .background(configuration.isPressed ? MagraColor.well : MagraColor.card, in: shape)
            .overlay {
                shape.strokeBorder(border, lineWidth: isSelected ? MagraLayout.chipSelectedBorder : MagraLayout.hairlineWidth)
            }
            .contentShape(shape)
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
                    .foregroundStyle(MagraColor.text2)
                if let url = component.sourceURL {
                    repository(url)
                }
                Text(LicencesText.licenceHeading(component))
                    .font(MagraType.section)
                    .foregroundStyle(MagraColor.text)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, MagraSpace.s)
                licenceText
            }
            .textSelection(.enabled)
            .magraTabPage()
        }
        .background(MagraColor.ground)
        .navigationTitle(component.name)
        .navigationBarTitleDisplayMode(.large)
        .accessibilityIdentifier("licences.componentDetail")
    }

    @ViewBuilder private var licenceText: some View {
        if paragraphs.isEmpty {
            Text("This package's licence is in Notices and attribution.")
                .font(MagraType.footnote)
                .foregroundStyle(MagraColor.text2)
        } else {
            MagraCard {
                VStack(alignment: .leading, spacing: MagraSpace.m) {
                    ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                        let isCopyright = paragraph.hasPrefix("Copyright")
                        Text(verbatim: paragraph)
                            .font(isCopyright ? MagraType.footnote : MagraType.body)
                            .foregroundStyle(isCopyright ? MagraColor.text2 : MagraColor.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func repository(_ url: URL) -> some View {
        MagraCard(padding: 0) {
            Button { openURL(url) } label: {
                MagraRow("Repository", subtitle: component.repositoryName ?? url.absoluteString, showsChevron: true)
                    .padding(.horizontal, MagraSpace.cardPadding)
            }
            .buttonStyle(MagraPlainButtonStyle())
            .accessibilityHint("Opens the repository in Safari")
            .accessibilityIdentifier("licences.repository")
        }
    }
}

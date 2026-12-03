import MagraUI
import SwiftUI

@main
struct MagraStarterApp: App {
    init() {
        assert(MagraConfig.accent.contrastProblems.isEmpty,
               "MagraConfig.accent: \(MagraConfig.accent.contrastProblems.joined(separator: "; "))")
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .magraAccent(MagraConfig.accent)
        }
        #if os(macOS)
        .defaultSize(width: 1100, height: 760)
        #endif
    }
}

/// Launch arguments for screenshots and UI tests: `-magraStart <section id>` opens that section,
/// `-magraSkipOnboarding YES` suppresses the first-run sheet,
/// `-magraScrollTo <anchor>` opens a long screen at a section.
enum LaunchOptions {
    static var startSection: String? { UserDefaults.standard.string(forKey: "magraStart") }
    static var skipsOnboarding: Bool { UserDefaults.standard.bool(forKey: "magraSkipOnboarding") }
    /// `-magraScrollTo <anchor>` scrolls a screen to a section anchor (screenshots of long screens).
    @MainActor static func scroll(_ reader: ScrollViewProxy) {
        guard let anchor = UserDefaults.standard.string(forKey: "magraScrollTo") else { return }
        reader.scrollTo(anchor, anchor: .top)
    }
}

/// One destinations list drives a tab bar on compact width and a sidebar on regular width and Mac.
struct RootView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @AppStorage("magra.onboarded") private var onboarded = false
    @State private var selection: String? = LaunchOptions.startSection ?? MagraConfig.sections.first?.id
    @State private var showsOnboarding = false

    var body: some View {
        navigation
            .sheet(isPresented: $showsOnboarding) {
                OnboardingScreen { onboarded = true; showsOnboarding = false }
                    .interactiveDismissDisabled()
            }
            .onAppear {
                showsOnboarding = MagraConfig.showsOnboarding && !onboarded && !LaunchOptions.skipsOnboarding
            }
    }

    @ViewBuilder private var navigation: some View {
        #if os(macOS)
        sidebar
        #else
        if sizeClass == .compact { tabs } else { sidebar }
        #endif
    }

    private var tabs: some View {
        TabView(selection: Binding(get: { selection ?? MagraConfig.sections.first?.id ?? "" }, set: { selection = $0 })) {
            ForEach(MagraConfig.sections) { section in
                NavigationStack { SectionScreen(section: section) }
                    .tabItem { Label(section.title, magra: section.icon) }
                    .tag(section.id)
            }
        }
        .magraTabBarBehaviour()
    }

    /// The rail's counterpart: icon in the accent, the current row on the card fill in the accent, semibold.
    /// Drawn by hand because the system selection puts white text on the accent, which fails on the light
    /// dark-mode accent.
    private var sidebar: some View {
        NavigationSplitView {
            List {
                ForEach(MagraConfig.sections) { section in
                    let isCurrent = section.id == selection
                    Button { selection = section.id } label: {
                        Label(section.title, magra: section.icon)
                            .font(isCurrent ? MagraType.bodyEmphasized : MagraType.body)
                            .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(MagraColor.text))
                            .frame(maxWidth: .infinity, minHeight: MagraLayout.minimumTapTarget, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(MagraPlainButtonStyle())
                    .listRowBackground(sidebarRowBackground(isCurrent))
                    .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
                }
            }
            .listStyle(.sidebar)
            .navigationTitle(MagraConfig.name)
        } detail: {
            NavigationStack {
                if let section = MagraConfig.sections.first(where: { $0.id == selection }) {
                    SectionScreen(section: section)
                } else {
                    MagraEmptyState("Nothing selected", message: "Choose a section in the sidebar.", icon: .layoutGrid)
                        .magraReadableColumn()
                        .padding(MagraSpace.screenPadding)
                }
            }
        }
    }
}

extension RootView {
    @ViewBuilder fileprivate func sidebarRowBackground(_ isCurrent: Bool) -> some View {
        if isCurrent {
            let shape = RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous)
            shape.fill(MagraColor.card)
                .overlay { shape.strokeBorder(MagraColor.hairline, lineWidth: MagraLayout.hairlineWidth) }
                .padding(.horizontal, MagraSpace.s)
        } else {
            Color.clear
        }
    }
}

/// The screen for one destination.
struct SectionScreen: View {
    let section: SectionConfig

    var body: some View {
        switch section.kind {
        case .overview: OverviewScreen(title: section.title)
        case .insight(let topic): InsightScreen(initialTopic: topic)
        case .fixtures: FixturesScreen(title: section.title)
        case .settings: SettingsScreen(title: section.title)
        case .placeholder:
            ScrollView {
                MagraEmptyState(section.title, message: "This section has no screen yet.", icon: section.icon)
                    .padding(.top, MagraSpace.l)
                    .magraTabPage()
            }
            .background(MagraColor.ground)
            .navigationTitle(section.title)
        }
    }
}

extension View {
    /// Large titles on iPhone and iPad tab pages; the Mac uses its window title.
    func magraLargeTitle(_ title: String) -> some View {
        #if os(iOS)
        self.navigationTitle(title).navigationBarTitleDisplayMode(.large)
        #else
        self.navigationTitle(title)
        #endif
    }

    func magraInlineTitle(_ title: String) -> some View {
        #if os(iOS)
        self.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        #else
        self.navigationTitle(title)
        #endif
    }
}

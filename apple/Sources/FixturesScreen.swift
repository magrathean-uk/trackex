import MagraUI
import SwiftUI

/// The acceptance fixture: long names, a large value, missing data, a failed read with Try Again and the
/// loading swap. Check it on a narrow phone, in the sidebar layout and at the largest accessibility size.
struct FixturesScreen: View {
    let title: String

    private enum ReadState { case failed, loading, loaded }
    @State private var readState: ReadState = .failed
    @State private var isRefreshing = false

    private struct Fixture: Identifiable {
        let id: Int
        let title: String
        let subtitle: String
        let value: String?
        let status: MagraStatus?
    }

    private let fixtures = [
        Fixture(id: 1, title: "Accounting Fundamentals, Corporate Finance for Lawyers and In-House Counsel: Advanced Cohort",
                subtitle: "SO-73EQ97-ACCOUNTING-FUNDAMENTALS · 30 Sep 2026", value: "£1,234,567.89",
                status: MagraStatus("Awaiting confirmation", tone: .warning)),
        Fixture(id: 2, title: "Valuation Essentials", subtitle: "SO-R4TVVT · 21 Jul 2026", value: nil,
                status: MagraStatus(MagraTrust.unavailable.rawValue, tone: .neutral)),
        Fixture(id: 3, title: "Financial Statement Analysis", subtitle: "SO-UR7HJW · 3 Apr 2026", value: "£3,240",
                status: MagraStatus("Paid", tone: .success)),
    ]

    var body: some View {
        ScrollViewReader { reader in ScrollView {
            VStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
                MagraSection("Long names", count: "\(fixtures.count)") {
                    MagraRows(fixtures) { fixture in
                        MagraRow(fixture.title, subtitle: fixture.subtitle, value: fixture.value,
                                 status: fixture.status, showsChevron: fixture.id == 1)
                    }
                }
                .id("names")

                MagraSection("Values") {
                    MagraMetricGrid {
                        MagraMetricTile("Revenue to date", icon: .poundSterling, value: "£1,234,567,890",
                                        comparison: MagraComparison("Last year", value: "£987,654,321"))
                        MagraMetricTile("Learners with a very long role name", icon: .users, value: "12,345",
                                        unit: "learners", note: "Across 214 organisations")
                    }
                    MagraRows([0, 1].map { FixtureID(id: $0) }) { item in
                        if item.id == 0 {
                            MagraMetricRow("Assessments", icon: .fileText, topic: .pink, value: nil,
                                           comparison: MagraComparison.average("30-day average", of: [], format: { "\($0)" }))
                        } else {
                            MagraMetricRow("Attendance", icon: .userCheck, topic: .indigo, value: "77", unit: "%",
                                           comparison: MagraComparison("30-day average", value: "75%"))
                        }
                    }
                }
                .id("values")

                MagraSection("Read states") {
                    switch readState {
                    case .failed:
                        MagraErrorState(message: "Records could not be read. Check your connection, then try again.") {
                            Task { await load() }
                        }
                    case .loading, .loaded:
                        MagraLoadingSwap(isLoading: readState == .loading, height: MagraLayout.tileMinHeight * 2) {
                            MagraCard {
                                VStack(alignment: .leading, spacing: MagraSpace.s) {
                                    Text("Records read").font(MagraType.cardTitle)
                                    Text("214 records, last read \(SampleData.periodEnd.formatted(.dateTime.day().month(.abbreviated).year())).")
                                        .font(MagraType.insight)
                                        .foregroundStyle(MagraColor.text2)
                                    Button("Read Again") { Task { await load() } }
                                        .buttonStyle(MagraSecondaryButtonStyle())
                                        .padding(.top, MagraSpace.xs)
                                }
                            }
                        }
                    }
                    MagraCard {
                        MagraTrendChart("Weekly readings", points: [], topic: .cyan) { "\($0)" }
                    }
                }
                .id("reads")
            }
            .magraTabPage()
        }
        .onAppear { LaunchOptions.scroll(reader) } }
        .background(MagraColor.ground)
        .magraLargeTitle(title)
    }

    private struct FixtureID: Identifiable { let id: Int }

    private func load() async {
        readState = .loading
        try? await Task.sleep(for: MagraDuration.busyMinimum * 4)
        readState = .loaded
    }
}

import MagraUI
import SwiftUI

/// A single-topic insight page: tinted ground, hero (original visual, finding, basis), chips that switch
/// between related insights, the trend chart, then the evidence rows.
struct InsightScreen: View {
    @State private var selection: String

    init(initialTopic: String) {
        _selection = State(initialValue: initialTopic)
    }

    private var topic: TopicConfig { MagraConfig.topic(selection) ?? MagraConfig.topics[0] }

    var body: some View {
        let insight = SampleData.insight(for: topic.id)
        ScrollViewReader { reader in ScrollView {
            VStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
                MagraInsightHero(insight.finding, basis: insight.basis,
                                 label: (topic.title, topic.icon, topic.hue), trust: insight.trust) {
                    MagraHeroFigure(value: insight.figure, unit: insight.unit,
                                    history: insight.points.map(\.value), topic: topic.hue)
                }
                .id(topic.id)
                .transition(.opacity)

                MagraSummaryChips(MagraConfig.topics.map { config in
                    MagraChip(id: config.id, title: config.title, value: SampleData.insight(for: config.id).reading,
                              icon: config.icon, topic: config.hue)
                }, selection: $selection)

                MagraCard {
                    MagraTrendChart(insight.chartTitle, points: insight.points, style: insight.chartStyle,
                                    topic: topic.hue, unit: insight.unit,
                                    averageName: insight.averageName, minimumAverageCount: 6, format: insight.format)
                        .id(topic.id)
                }
                .id("chart")

                MagraSection("About this figure") {
                    MagraRows(rows(insight)) { row in
                        MagraRow(row.title, value: row.value)
                    }
                }
            }
            .magraTabPage(ground: false)
        }
        .onAppear { LaunchOptions.scroll(reader) } }
        .magraInsightGround(topic.hue)
        .magraInlineTitle(topic.title)
    }

    private struct FactRow: Identifiable {
        var id: String { title }
        let title: String
        let value: String
    }

    private func rows(_ insight: TopicInsight) -> [FactRow] {
        let certain = insight.points.filter { !$0.isUncertain }
        return [
            FactRow(title: "Readings", value: "\(insight.points.count) weeks"),
            FactRow(title: "Uncertain readings", value: "\(insight.points.count - certain.count)"),
            FactRow(title: "Trust", value: insight.trust.rawValue),
        ]
    }
}

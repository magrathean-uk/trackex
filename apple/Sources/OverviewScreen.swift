import MagraUI
import SwiftUI

/// A multi-topic tab page: neutral ground, metric grid, then sections of rows. Topic rows open their insight.
struct OverviewScreen: View {
    let title: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
                Text("1 programme running · 14 learners")
                    .font(MagraType.subtitle)
                    .foregroundStyle(MagraColor.text2)

                MagraMetricGrid {
                    ForEach(MagraConfig.topics) { topic in
                        let insight = SampleData.insight(for: topic.id)
                        MagraMetricTile(topic.title, icon: topic.icon, value: insight.figure,
                                        numericValue: insight.points.last?.value, unit: insight.unit,
                                        comparison: insight.comparison,
                                        topic: topic.hue)
                    }
                }

                MagraSection("Insights", count: "\(MagraConfig.topics.count)") {
                    MagraRows(MagraConfig.topics) { topic in
                        let insight = SampleData.insight(for: topic.id)
                        NavigationLink(value: topic.id) {
                            MagraMetricRow(topic.title, icon: topic.icon, topic: topic.hue,
                                           value: insight.figure, numericValue: insight.points.last?.value,
                                           unit: insight.unit,
                                           comparison: MagraComparison("Latest", value: insight.points.last.map {
                                               $0.date.formatted(.dateTime.day().month(.abbreviated).year())
                                           } ?? MagraTrust.unavailable.rawValue),
                                           opens: true)
                        }
                        .buttonStyle(MagraPlainButtonStyle(bleed: MagraSpace.cardPadding))
                    }
                }

                MagraSection("Recent orders", count: "\(SampleData.orders.count)") {
                    MagraRows(SampleData.orders) { order in
                        MagraRow(order.course, subtitle: "\(order.id) · \(order.date)", value: order.total,
                                 status: MagraStatus(order.status, tone: order.tone))
                    }
                }
            }
            .magraTabPage()
        }
        .background(MagraColor.ground)
        .magraLargeTitle(title)
        .navigationDestination(for: String.self) { topic in
            InsightScreen(initialTopic: topic)
        }
    }
}

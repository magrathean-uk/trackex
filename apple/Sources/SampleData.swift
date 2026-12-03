// Sample content for the starter. Replace with the product's own data source; keep the shapes:
// a finding states what changed and against what, never praise; missing values stay nil, never zero.

import Foundation
import MagraUI

struct TopicInsight: Sendable {
    let finding: String
    let basis: String
    let figure: String
    let unit: String?
    let trust: MagraTrust
    let chartTitle: String
    let chartStyle: MagraTrendChart.Style
    let averageName: String
    let points: [MagraTrendPoint]
    let format: @Sendable (Double) -> String
    /// The chip's short reading ("77%", "7 of 14").
    let reading: String
    /// The named comparison under the figure on the overview; nil when there is nothing fair to compare with.
    let comparison: MagraComparison?
}

enum SampleData {
    /// The last day of the sample period (30 Nov 2026).
    static let periodEnd: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 12)) ?? .now
    }()

    static func weekly(_ values: [Double], uncertainLast: Bool = false) -> [MagraTrendPoint] {
        values.enumerated().map { index, value in
            let weeksBack = values.count - 1 - index
            let date = Calendar.current.date(byAdding: .day, value: -7 * weeksBack, to: periodEnd) ?? periodEnd
            return MagraTrendPoint(date: date, value: value, isUncertain: uncertainLast && index == values.count - 1)
        }
    }

    static func insight(for topic: String) -> TopicInsight {
        switch topic {
        case "completion":
            return TopicInsight(
                finding: "Completion is 2 learners behind the programme target",
                basis: "7 of 14 learners have finished; the plan for 30 Nov 2026 was 9.",
                figure: "7", unit: "of 14", trust: .exact,
                chartTitle: "Learners completed", chartStyle: .bars, averageName: "8-week average",
                points: weekly([0, 1, 1, 2, 3, 4, 6, 7]),
                format: { "\(Int($0.rounded()))" }, reading: "7 of 14",
                comparison: MagraComparison("Plan for 30 Nov", value: "9 of 14"))
        case "assessments":
            return TopicInsight(
                finding: "Assessment marks fell 4 points this month",
                basis: "Mean mark across 38 submitted assessments, November 2026 against October 2026.",
                figure: "68%", unit: nil, trust: .derived,
                chartTitle: "Mean assessment mark", chartStyle: .line, averageName: "8-week average",
                points: weekly([73, 72, 74, 71, 70, 69, 67, 68], uncertainLast: true),
                format: { "\(Int($0.rounded()))%" }, reading: "68%",
                comparison: MagraComparison("October", value: "72%"))
        case "spend":
            // Every figure is derived from the weekly invoices and the budget, so the finding cannot
            // contradict the chart: spent so far against the budget's share for the months elapsed.
            let weeks: [Double] = [1_120, 1_480, 1_310, 1_250, 1_390, 1_420, 1_510, 1_280]
            let quarterlyBudget = 18_000.0
            let monthsElapsed = 2.0  // October and November of the October to December quarter
            let spent = weeks.reduce(0, +)
            let proRata = quarterlyBudget * monthsElapsed / 3
            let gap = proRata - spent
            let pounds: @Sendable (Double) -> String = { "£\(Int($0.rounded()).formatted())" }
            let finding = gap == 0 ? "Spend is exactly on the pro-rata budget"
                : "Spend is \(pounds(abs(gap))) \(gap > 0 ? "under" : "over") the pro-rata budget"
            return TopicInsight(
                finding: finding,
                basis: "Invoiced training spend, 1 Oct to 30 Nov 2026, against \(pounds(proRata)): two months of the "
                    + "\(pounds(quarterlyBudget)) quarterly budget.",
                figure: pounds(spent), unit: nil, trust: .exact,
                chartTitle: "Weekly spend", chartStyle: .bars, averageName: "8-week average",
                points: weekly(weeks, uncertainLast: true),
                format: pounds, reading: pounds(spent),
                comparison: MagraComparison("Pro-rata budget", value: pounds(proRata)))
        default:
            return TopicInsight(
                finding: "Attendance rose 6 points over eight weeks",
                basis: "Weekly attendance across 14 learners, 5 Oct to 30 Nov 2026.",
                figure: "77%", unit: nil, trust: .derived,
                chartTitle: "Weekly attendance", chartStyle: .line, averageName: "8-week average",
                points: weekly([71, 74, 72, 76, 75, 78, 79, 77], uncertainLast: true),
                format: { "\(Int($0.rounded()))%" }, reading: "77%",
                comparison: MagraComparison.average("8-week average", of: [71, 74, 72, 76, 75, 78, 79, 77],
                                                    format: { "\(Int($0.rounded()))%" }))
        }
    }

    struct Order: Identifiable, Sendable {
        let id: String
        let course: String
        let date: String
        let total: String
        let status: String
        let tone: MagraStatus.Tone
    }

    static let orders = [
        Order(id: "SO-73EQ97", course: "Accounting Fundamentals, Corporate Finance for Lawyers", date: "30 Sep 2026",
              total: "£2,426", status: "Confirmed", tone: .info),
        Order(id: "SO-R4TVVT", course: "Valuation Essentials", date: "21 Jul 2026", total: "£2,175",
              status: "Delivered", tone: .info),
        Order(id: "SO-UR7HJW", course: "Financial Statement Analysis", date: "3 Apr 2026", total: "£3,240",
              status: "Paid", tone: .success),
    ]
}

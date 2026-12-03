// Renders the MagraUI sample screen to PNG (light and dark) and checks every SF Symbol name resolves.
// Usage: swift run MagraSnapshots <output-directory>

import AppKit
import MagraUI
import SwiftUI

struct Order: Identifiable {
    let id: String
    let course: String
    let date: String
    let total: String
    let status: MagraStatus
}

struct SampleScreen: View {
    let orders = [
        Order(id: "SO-73EQ97", course: "Accounting Fundamentals, Corporate Finance for Lawyers", date: "30 Sep 2026", total: "£2,426", status: MagraStatus("Confirmed", tone: .info)),
        Order(id: "SO-R4TVVT", course: "Valuation Essentials", date: "21 Jul 2026", total: "£2,175", status: MagraStatus("Confirmed", tone: .info)),
        Order(id: "SO-UR7HJW", course: "Financial Statement Analysis", date: "3 Apr 2026", total: "£3,240", status: MagraStatus("Delivered", tone: .info)),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Hartley Pryce LLP").magraKicker()
                Text("Overview").font(MagraType.pageTitle)
                Text("1 programme running").font(MagraType.subtitle).foregroundStyle(MagraColor.text2)
            }
            .padding(.top, MagraSpace.xl)
            MagraMetricGrid {
                MagraMetricTile("In progress", icon: .clock, value: "7", unit: "learners")
                MagraMetricTile("Completed", icon: .circleCheck, value: "7", unit: "of 14", meter: (0.5, MagraColor.success))
                MagraMetricTile("Attendance", icon: .userCheck, value: "83%", meter: (0.83, MagraColor.seriesAttendance))
                MagraMetricTile("Days left", icon: .calendar, value: "19", note: "Until the programme ends")
            }
            MagraSection("Recent orders", count: "3", actionTitle: "All", action: {}) {
                MagraRows(orders) { order in
                    MagraRow(order.course, subtitle: "\(order.id) · \(order.date)", value: order.total, status: order.status, showsChevron: true)
                }
            }
            MagraSection("Attendance") {
                MagraCard {
                    VStack(alignment: .leading, spacing: MagraSpace.s) {
                        HStack { Text("Associate Solicitor").font(MagraType.bodyEmphasized); Spacer(); Text("64%").font(MagraType.bodyEmphasized).monospacedDigit() }
                        MagraMeter(share: 0.64, tint: MagraColor.seriesAttendance, label: "Associate Solicitor 64%")
                        HStack(spacing: MagraSpace.m) { MagraTrustLabel(.derived); MagraTrustLabel(.estimated); MagraTrustLabel(.unavailable) }
                    }
                }
            }
            MagraErrorState(message: "Records could not be read. Check your connection, then try again.", retry: {})
            MagraEmptyState("No orders yet", message: "Orders appear here once the training provider confirms them.", icon: .receiptText)
            Button("Continue") {}.buttonStyle(MagraPrimaryButtonStyle())
        }
        .magraTabPage()
        .magraAccent(.portalGreen)
        .frame(width: 390)
    }
}

struct InsightSample: View {
    @State private var selection = "attendance"
    let points: [MagraTrendPoint] = {
        let values: [Double] = [71, 74, 72, 76, 75, 78, 79, 77]
        let end = Date(timeIntervalSince1970: 1_796_040_000) // 30 Nov 2026, 12:00 UTC
        return values.enumerated().map { index, value in
            MagraTrendPoint(date: end.addingTimeInterval(Double(index - values.count + 1) * 7 * 86_400), value: value,
                            isUncertain: index == values.count - 1)
        }
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
            MagraInsightHero("Attendance rose 6 points over eight weeks",
                             basis: "Weekly attendance across 14 learners, 5 Oct to 30 Nov 2026.",
                             label: ("Attendance", .userCheck, .indigo), trust: .derived) {
                MagraHeroFigure(value: "77%", history: points.map(\.value), topic: .indigo)
            }
            MagraSummaryChips([
                MagraChip(id: "attendance", title: "Attendance", value: "77%", icon: .userCheck, topic: .indigo),
                MagraChip(id: "completion", title: "Completion", value: "7 of 14", icon: .circleCheck, topic: .orange),
                MagraChip(id: "assessments", title: "Assessments", value: "12", icon: .fileText, topic: .pink),
            ], selection: $selection)
            MagraCard {
                MagraTrendChart("Weekly attendance", points: points, topic: .indigo, averageName: "8-week average",
                                minimumAverageCount: 6) { "\(Int($0.rounded()))%" }
            }
            MagraRows([1, 2].map { RowID(id: $0) }) { row in
                if row.id == 1 {
                    MagraMetricRow("Completion", icon: .circleCheck, topic: .orange, value: "7", unit: "of 14",
                                   comparison: MagraComparison("Programme target", value: "12 of 14"), opens: true)
                } else {
                    MagraMetricRow("Assessments", icon: .fileText, topic: .pink, value: nil)
                }
            }
        }
        .magraTabPage(ground: false)
        .magraInsightGround(.indigo)
        .magraAccent(.portalGreen)
        .frame(width: 390)
    }
}

struct RowID: Identifiable { let id: Int }

@MainActor
func render<V: View>(_ view: V, _ appearance: NSAppearance.Name, to url: URL) throws {
    NSAppearance.current = NSAppearance(named: appearance)
    NSApplication.shared.appearance = NSAppearance(named: appearance)
    let scheme: ColorScheme = appearance == .darkAqua ? .dark : .light
    let renderer = ImageRenderer(content: view.environment(\.colorScheme, scheme).environment(\.horizontalSizeClass, .compact))
    renderer.scale = 2
    guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
          let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "MagraSnapshots", code: 1)
    }
    try png.write(to: url)
}

let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? ".")
let missing = MagraIcon.allCases.filter { NSImage(systemSymbolName: $0.systemName, accessibilityDescription: nil) == nil }
let trustMissing = ["checkmark.seal", "function", "plusminus", "exclamationmark.circle", "minus.circle"].filter {
    NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil
}
print("icons: \(MagraIcon.allCases.count), missing SF Symbols: \(missing.map(\.systemName) + trustMissing)")
MainActor.assumeIsolated {
    do {
        try render(SampleScreen(), .aqua, to: output.appendingPathComponent("magraui-light.png"))
        try render(SampleScreen(), .darkAqua, to: output.appendingPathComponent("magraui-dark.png"))
        try render(InsightSample(), .aqua, to: output.appendingPathComponent("magraui-insight-light.png"))
        try render(InsightSample(), .darkAqua, to: output.appendingPathComponent("magraui-insight-dark.png"))
        print("rendered")
    } catch {
        print("render failed: \(error)")
        exit(1)
    }
}

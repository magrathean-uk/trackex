import SwiftUI
import TrackexImport
import TrackexUI

/// What the imports of this screen ended with: the latest result on its own, near the top, and the earlier ones
/// under one disclosure, each as a concise headline with its counts behind it (#308).
extension ImportView {
    @ViewBuilder var latestResultSection: some View {
        if let latest = ImportReportWindow.split(model.report).latest {
            Section("Latest result") {
                resultRow(latest, showsPartialNote: true)
            }
        }
    }

    @ViewBuilder var earlierResultsSection: some View {
        let earlier = ImportReportWindow.split(model.report).earlier
        if !earlier.isEmpty {
            Section {
                DisclosureGroup("Earlier results (\(earlier.count))") {
                    ForEach(earlier) { line in resultRow(line, showsPartialNote: false) }
                }
                .accessibilityIdentifier("import.earlierResults")
            } footer: {
                Text("Only the last \(ImportReportWindow.limit) results are kept on this screen. Recent imports lists the rest.")
            }
        }
    }

    /// The headline and, behind a disclosure, the counts. A partial result says so outside the disclosure, so a
    /// cancelled or stopped import is never hidden behind a tap.
    private func resultRow(_ line: ImportReportLine, showsPartialNote: Bool) -> some View {
        let summary = line.summary
        return VStack(alignment: .leading, spacing: MagraSpace.xs) {
            if showsPartialNote, let note = summary.partialNote {
                Label(note, systemImage: "exclamationmark.circle")
                    .font(MagraType.footnote)
                    .foregroundStyle(MagraColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup {
                if !showsPartialNote, let note = summary.partialNote {
                    Text(note).font(MagraType.footnote).foregroundStyle(MagraColor.text2)
                }
                ledger(summary.counts.map { CountLine(title: $0.title, value: $0.value) })
            } label: {
                VStack(alignment: .leading, spacing: MagraSpace.xs) {
                    Text(summary.title).font(MagraType.bodyEmphasized).foregroundStyle(MagraColor.text)
                    Text(summary.headline).font(MagraType.caption).foregroundStyle(MagraColor.text2)
                }
            }
        }
    }
}

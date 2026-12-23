import SwiftUI
import TrackexCore
import TrackexUI

/// The calendar button over a list of days: a date chosen in the system's date picker scrolls the list to the nearest
/// recorded day, which is also spoken, because it can be another one than was asked for.
struct DaysJump: ViewModifier {
    let days: [DaySummary]
    let proxy: ScrollViewProxy
    @State private var choosing = false
    @State private var target: LocalDay?

    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if !days.isEmpty {
                        Button("Go to Date", systemImage: "calendar") { choosing = true }
                            .accessibilityIdentifier("days.jump")
                    }
                }
            }
            .sheet(isPresented: $choosing, onDismiss: scroll) {
                if let range = DayJump.range(days) {
                    DaysJumpSheet(range: range) { target = $0 }
                }
            }
    }

    /// Once the sheet has gone, so the list is the view on screen when it moves.
    private func scroll() {
        guard let wanted = target else { return }
        target = nil
        guard let day = DayJump.nearest(to: wanted, in: days) else { return }
        proxy.scrollTo(day, anchor: .center)
        AccessibilityNotification.Announcement(DaysText.fullDate(day)).post()
    }
}

/// "Go to Date": the system's calendar over the range of recorded days.
struct DaysJumpSheet: View {
    let range: ClosedRange<Date>
    let go: (LocalDay) -> Void
    @State private var date: Date
    @Environment(\.dismiss) private var dismiss

    init(range: ClosedRange<Date>, go: @escaping (LocalDay) -> Void) {
        self.range = range
        self.go = go
        _date = State(initialValue: range.upperBound)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                DatePicker("Date", selection: $date, in: range, displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .labelsHidden()
                    .padding(.horizontal, MagraSpace.l)
            }
            .navigationTitle("Go to Date")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Go") {
                        go(DaysSummary.today(date))
                        dismiss()
                    }
                    .accessibilityIdentifier("days.jump.go")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

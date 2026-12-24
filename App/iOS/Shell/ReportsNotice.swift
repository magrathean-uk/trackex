import SwiftUI

/// The words of the one notice for people who update: from 2027.1.0 the app sends crash reports and usage counts,
/// and the App Store notes of that version did not say so (#9). First run says the same on its Privacy page.
enum ReportsNotice {
    static let title = "Crash reports and usage counts"
    static let message = "From version 2027.1.0 the iPhone app sends anonymous crash reports and daily usage counts "
        + "to Magrathean's own servers. They never include your location, routes or zones, and there is no setting "
        + "for them. The notes for 2027.1.0 should have said so."
    static let readNotice = OnboardingCopy.Privacy.privacyNotice
    static let dismiss = "OK"

    /// Never over sample data: leaving it goes through first run, which says the same.
    static func isShown(due: Bool, sampleData: Bool) -> Bool { due && !sampleData }
}

extension View {
    /// The notice as a system alert. Either button settles it for good.
    func reportsNotice(isPresented: Bool, openNotice: @escaping () -> Void, settle: @escaping () -> Void) -> some View {
        alert(ReportsNotice.title, isPresented: Binding(get: { isPresented }, set: { if !$0 { settle() } })) {
            Button(ReportsNotice.readNotice) {
                settle()
                openNotice()
            }
            Button(ReportsNotice.dismiss, role: .cancel) { settle() }
        } message: {
            Text(ReportsNotice.message)
        }
    }
}

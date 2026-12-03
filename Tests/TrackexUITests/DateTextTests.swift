import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

@Suite struct DateTextTests {
    @Test(arguments: [
        ("2026-11-07", "Sat 7 Nov 2026"),
        ("2025-06-16", "Mon 16 Jun 2025"),
        ("2026-09-08", "Tue 8 Sep 2026"),
        ("2024-02-29", "Thu 29 Feb 2024"),
        ("9999-12-31", "Fri 31 Dec 9999")
    ])
    func dayTitleReadsLikeTheMockup(_ iso: String, _ expected: String) throws {
        let day = try #require(LocalDay(iso))
        #expect(TrackexDateText.dayTitle(day) == expected)
    }
}

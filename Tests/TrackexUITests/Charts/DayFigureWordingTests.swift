import Testing
@testable import TrackexUI

@Suite("Day figure wording")
struct DayFigureWordingTests {
    @Test func durationIsSpokenInWords() {
        #expect(DayFormat.durationSpoken(75 * 60) == "1 hour 15 minutes")
        #expect(DayFormat.durationSpoken(2 * 3600 + 60) == "2 hours 1 minute")
        #expect(DayFormat.durationSpoken(60) == "1 minute")
        #expect(DayFormat.durationSpoken(0) == "0 minutes")
        #expect(DayFormat.duration(75 * 60) == "1 h 15 min")
    }
}

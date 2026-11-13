import Foundation
import Testing
@testable import TrackexTracking

/// Core Location rejects `CLMonitor` names that are not alphanumeric.
@Suite struct MonitorNameTests {
    @Test func everyMonitorNameIsAlphanumeric() {
        let names = MonitorNames.all
        for name in names {
            #expect(name.range(of: "^[A-Za-z0-9]+$", options: .regularExpression) != nil)
        }
        let rejected = "trackex-zone-sleep"
        #expect(rejected.range(of: "^[A-Za-z0-9]+$", options: .regularExpression) == nil)
    }
}

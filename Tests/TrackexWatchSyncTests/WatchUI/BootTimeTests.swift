import Foundation
import Testing

/// When the watch started, as the watch screen and the complication read it.
@Suite struct BootTimeTests {
    /// The one boot-time calculation, for the watch screen and the face (`BootRecord.currentBootTime` calls it).
    @Test func theBootTimeIsTheKernelsOrTheClockLessTheUptime() {
        let clock = Date(timeIntervalSince1970: 1_781_100_000)
        func boot(_ kernel: timeval?) -> TimeInterval { ComplicationRestart.bootTime(kernel: kernel, now: clock, uptime: 40_000) }
        #expect(boot(timeval(tv_sec: 1_781_000_000, tv_usec: 250_000)) == 1_781_000_000.25)
        #expect(boot(nil) == 1_781_060_000, "the kernel gave no answer")
        #expect(boot(timeval()) == 1_781_060_000, "an empty answer is none")
    }

    @Test func theAppAddsNoBootTimeCalculationOfItsOwn() throws {
        let root = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("App/Watch/System/BootTime.swift"), encoding: .utf8)
        #expect(source.contains("ComplicationRestart.currentBootTime()"))
        #expect(!source.contains("sysctlbyname") && !source.contains("systemUptime"))
    }
}

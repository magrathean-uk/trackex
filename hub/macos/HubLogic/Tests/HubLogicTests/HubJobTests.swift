import Foundation
import Testing
@testable import HubLogic

/// What the app concludes from launchd, from the hub's log and while a new hub starts. Synthetic text only.
@Suite struct HubJobTests {
    private func job(_ lines: String...) -> HubJob {
        HubJob(launchctlPrint: "gui/501/com.example.hub = {\n" + lines.map { "\t\($0)\n" }.joined() + "}\n")
    }

    @Test func onlyAJobWithoutAProcessAfterAnErrorIsFailing() {
        #expect(!job("state = running", "pid = 412", "last exit code = (never exited)").isFailing)
        #expect(!job("state = running", "pid = 412", "last exit code = 1").isFailing, "it was started again")
        #expect(job("state = spawn scheduled", "last exit code = 1").isFailing)
        #expect(job("state = not running", "last exit code = 78: EX_CONFIG").isFailing)
        #expect(job("state = not running", "last terminating signal = Killed: 9").isFailing)
        #expect(!job("state = not running", "last exit code = 0").isFailing)
        #expect(!job("state = not running", "last exit code = (never exited)").isFailing)
        #expect(!HubJob(launchctlPrint: "").isFailing, "unknown text is no failure")
    }

    @Test func theLastLogLineSkipsEmptyLinesAndABrokenFirstCharacter() {
        #expect(HubLog.lastLine(of: Data("one\ntwo\n\n  \n".utf8)) == "two")
        #expect(HubLog.lastLine(of: Data([0xA9]) + Data(" cut\nwhole\n".utf8)) == "whole")
        #expect(HubLog.lastLine(of: Data()) == nil)
    }

    @Test func setUpPairsOnlyOnceTheHubItselfAnswers() {
        func snapshot(running: Bool, state: String) -> HubSnapshot {
            let status = HubStatus(version: "1.0.0", hubUrl: "https://hub.example.test:8443", lan: true, running: running,
                                   state: state, devicesActive: 0, tlsPin: nil)
            return HubSnapshot(read: true, configExists: true, installed: true, loaded: true, statusRead: .answered(status))
        }
        let starting = snapshot(running: false, state: "no_answer")
        #expect(HubStart.judge(starting, waited: 0) == .waiting)
        #expect(HubStart.judge(starting, waited: HubStart.limit - 1) == .waiting)
        #expect(HubStart.judge(snapshot(running: true, state: "running"), waited: 5) == .ready)
        guard case .failed = HubStart.judge(starting, waited: HubStart.limit) else {
            Issue.record("a hub that never answers must end the wait")
            return
        }
        // A hub that ended with an error is reported at once, with its own words.
        var failing = starting
        failing.failing = true
        failing.lastLogLine = "cannot bind 0.0.0.0:8443"
        guard case .failed(let reason) = HubStart.judge(failing, waited: 1) else {
            Issue.record("a failing hub must end the wait")
            return
        }
        #expect(reason.contains("cannot bind 0.0.0.0:8443"))
    }
}

import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// Launch causes: a reboot, an OS termination and a user launch read apart in the `launch` line.
@MainActor
@Suite struct EngineLaunchTests {
    struct Case: Sendable, CustomStringConvertible {
        var reason: LaunchReason
        var stored: TimeInterval?
        var boot: TimeInterval
        var cause: LaunchCause
        var afterReboot: Bool
        var description: String { "\(reason) stored \(stored.map { "\($0)" } ?? "none") boot \(boot)" }
    }

    nonisolated static let cases: [Case] = [
        Case(reason: .user, stored: nil, boot: 1000, cause: .user, afterReboot: false),
        Case(reason: .user, stored: 1000, boot: 1000, cause: .user, afterReboot: false),
        Case(reason: .user, stored: 1000, boot: 9000, cause: .user, afterReboot: true),
        Case(reason: .location, stored: 1000, boot: 1000, cause: .osTermination, afterReboot: false),
        Case(reason: .location, stored: 1000, boot: 1000 + LaunchCause.bootToleranceSeconds, cause: .osTermination, afterReboot: false),
        Case(reason: .location, stored: 1000, boot: 1001 + LaunchCause.bootToleranceSeconds, cause: .reboot, afterReboot: true),
        Case(reason: .location, stored: nil, boot: 1000, cause: .reboot, afterReboot: true),
        Case(reason: .background, stored: 1000, boot: 1003, cause: .osTermination, afterReboot: false),
        Case(reason: .background, stored: 1000, boot: 5000, cause: .reboot, afterReboot: true)
    ]

    @Test(arguments: cases)
    func classifiesTheLaunch(_ c: Case) {
        let result = LaunchCause.classify(reason: c.reason, storedBootTime: c.stored, bootTime: c.boot)
        #expect(result.cause == c.cause)
        #expect(result.afterReboot == c.afterReboot)
    }

    func launch(_ reason: LaunchReason, state: MemoryEngineState, boot: TimeInterval) -> (EngineRig, [String: DiagnosticsValue]?) {
        let rig = EngineRig(ScriptedLocationSource([], holdsOpen: true), state: state, bootTime: boot)
        rig.engine.start(launch: reason)
        let fields = rig.diagnostics.events(.launch).first?.fields
        rig.engine.stop()
        return (rig, fields)
    }

    @Test func aUserLaunchThenAnOSTerminationThenARebootLogThreeCauses() {
        let state = MemoryEngineState()
        let (_, user) = launch(.user, state: state, boot: Fix.bootTime)
        #expect(state.stored?.bootTime == Fix.bootTime, "the launch records its boot")
        let (_, termination) = launch(.location, state: state, boot: Fix.bootTime + 2)
        let (_, reboot) = launch(.location, state: state, boot: Fix.bootTime + 86_400)
        #expect(user?["cause"] == .string("user"))
        #expect(termination?["cause"] == .string("os_termination"))
        #expect(termination?["reason"] == .string("location"))
        #expect(reboot?["cause"] == .string("reboot"))
        #expect(reboot?["reason"] == .string("location"))
        #expect(reboot?["after_reboot"] == .bool(true))
        #expect(state.stored?.bootTime == Fix.bootTime + 86_400)
    }
}

import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexWatchSync

private let t0 = Date(timeIntervalSince1970: 1_781_604_000)

/// Synthetic positions only: a fix `metres` north of an arbitrary origin, taken `at` seconds after t0.
private func fix(north metres: Double, accuracy: Double = 10, at seconds: TimeInterval = 0) -> PresenceAnswer.Fix {
    let metresPerDegree = 2 * Double.pi * Contract.earthRadiusMetres / 360
    return PresenceAnswer.Fix(
        latitude: 10 + metres / metresPerDegree, longitude: 20, horizontalAccuracy: accuracy,
        timestamp: t0.addingTimeInterval(seconds))
}

/// One pair of fixes, with the verdict and the proof they must give at `arrival`.
private struct EdgeCase {
    let phone: PresenceAnswer.Fix?
    let watch: PresenceAnswer.Fix?
    let verdict: PresenceAnswer.Verdict
    let proven: Bool

    init(_ phone: PresenceAnswer.Fix?, _ watch: PresenceAnswer.Fix?, _ verdict: PresenceAnswer.Verdict, proven: Bool) {
        self.phone = phone
        self.watch = watch
        self.verdict = verdict
        self.proven = proven
    }
}

/// The answer arrives 5 s after t0, both fixes taken at t0 unless a test says otherwise.
private let arrival = t0.addingTimeInterval(5)

/// The phone's answer to a presence ping: its dictionary, and the verdict that says whether the phone is near.
@Suite struct PresenceAnswerTests {
    @Test func theAnswerRoundTripsWithAndWithoutAFix() {
        let id = UUID()
        let bare = PresenceAnswer(pingID: id, fix: nil)
        #expect(PresenceAnswer(userInfo: bare.userInfo) == bare)
        let full = PresenceAnswer(pingID: id, fix: fix(north: 0))
        #expect(full.validAt == t0)
        #expect(PresenceAnswer(userInfo: full.userInfo) == full)
        let vouched = PresenceAnswer(pingID: id, fix: fix(north: 0), validAt: t0.addingTimeInterval(400))
        #expect(PresenceAnswer(userInfo: vouched.userInfo) == vouched)
        // A phone build without `valid_at` vouches for the fix at its own time.
        var legacy = vouched.userInfo
        legacy.removeValue(forKey: "valid_at")
        #expect(PresenceAnswer(userInfo: legacy) == full)
    }

    @Test func noOtherMessageIsTakenForAnAnswer() {
        let ping = PresencePing(sentAt: Date(timeIntervalSince1970: 1_781_604_010))
        #expect(PresenceAnswer(userInfo: ping.userInfo) == nil)
        #expect(PresencePing(userInfo: PresenceAnswer(pingID: ping.id, fix: nil).userInfo) == nil)
        #expect(PresenceAnswer(userInfo: WatchPayloadCodec.envelope(Data("{}".utf8))) == nil)
        #expect(PresenceAnswer(userInfo: ["pilot_log_request": UUID().uuidString]) == nil)
        var partial = PresenceAnswer(pingID: ping.id, fix: fix(north: 0)).userInfo
        partial.removeValue(forKey: "fix_at")
        #expect(PresenceAnswer(userInfo: partial) == nil)
        #expect(PresenceAnswer(userInfo: [PresenceAnswer.key: "not an id"]) == nil)
    }

    @Test func farBeyondOneHundredAndFiftyMetresPlusBothAccuracies() {
        let phone = PresenceAnswer(pingID: UUID(), fix: fix(north: 0))
        #expect(phone.verdict(watch: fix(north: 150), at: arrival) == .near)
        #expect(phone.verdict(watch: fix(north: 165), at: arrival) == .near)
        #expect(phone.verdict(watch: fix(north: 175), at: arrival) == .far)
        #expect(phone.verdict(watch: fix(north: 300), at: arrival) == .far)
        #expect(phone.verdict(watch: fix(north: 300, accuracy: 150), at: arrival) == .near)
        #expect(abs((phone.distance(watch: fix(north: 300)) ?? 0) - 300) < 1)
    }

    /// Review of round 3: a near verdict proves proximity only from two current fixes at most 150 m apart, never
    /// from the fallback (no phone fix, a stale one, no watch fix, or a gap inside the accuracies' allowance).
    @Test func onlyCurrentFixesWithinOneHundredAndFiftyMetresProveNear() {
        let phone = PresenceAnswer(pingID: UUID(), fix: fix(north: 0))
        #expect(phone.provesNear(watch: fix(north: 150), at: arrival))
        #expect(!phone.provesNear(watch: fix(north: 165), at: arrival))
        #expect(phone.verdict(watch: fix(north: 165), at: arrival) == .near)
        #expect(!phone.provesNear(watch: nil, at: arrival))
        let bare = PresenceAnswer(pingID: UUID(), fix: nil)
        #expect(bare.verdict(watch: fix(north: 0), at: arrival) == .near && !bare.provesNear(watch: fix(north: 0), at: arrival))
        let old = PresenceAnswer(pingID: UUID(), fix: fix(north: 0, at: -60))
        #expect(!old.provesNear(watch: fix(north: 0), at: arrival))
        #expect(!phone.provesNear(watch: fix(north: 0, at: -60), at: arrival))
    }

    /// The verdict and its proof come from one judgement, so each edge is checked for both, and the event carries the
    /// same two: 150 m bounds the proof, the accuracies widen only the verdict, and 30 s bounds the age of each fix.
    @Test func theEventCarriesTheVerdictAndItsProofAtEveryEdge() {
        let origin = fix(north: 0)
        let cases: [EdgeCase] = [
            EdgeCase(origin, fix(north: 149.9), .near, proven: true),
            EdgeCase(origin, fix(north: 150.1), .near, proven: false),
            EdgeCase(origin, fix(north: 169.9), .near, proven: false),
            EdgeCase(origin, fix(north: 170.1), .far, proven: false),
            EdgeCase(origin, fix(north: 169.9, accuracy: 0), .far, proven: false),
            EdgeCase(origin, fix(north: 149.9, accuracy: 5000), .near, proven: true),
            EdgeCase(fix(north: 0, at: -25), fix(north: 0, at: -25), .near, proven: true),
            EdgeCase(fix(north: 0, at: -26), origin, .near, proven: false),
            EdgeCase(origin, fix(north: 0, at: -26), .near, proven: false),
            EdgeCase(fix(north: 0, at: 35), origin, .near, proven: true),
            EdgeCase(fix(north: 0, at: 36), origin, .near, proven: false),
            EdgeCase(fix(north: 0, at: -26), fix(north: 5000), .near, proven: false),
            EdgeCase(origin, fix(north: 5000, at: -26), .near, proven: false),
            EdgeCase(nil, origin, .near, proven: false),
            EdgeCase(origin, nil, .near, proven: false),
            EdgeCase(nil, nil, .near, proven: false),
            EdgeCase(fix(north: 0, accuracy: -1), origin, .near, proven: false),
            EdgeCase(origin, fix(north: 0, accuracy: -1), .near, proven: false)
        ]
        for (index, one) in cases.enumerated() {
            let answer = PresenceAnswer(pingID: UUID(), fix: one.phone)
            #expect(answer.verdict(watch: one.watch, at: arrival) == one.verdict, "case \(index)")
            #expect(answer.provesNear(watch: one.watch, at: arrival) == one.proven, "case \(index)")
            #expect(answer.policyEvent(watch: one.watch, at: arrival)
                == .presenceAnswer(pingID: answer.pingID, verdict: one.verdict, proven: one.proven), "case \(index)")
        }
    }

    /// A phone fix the phone does not vouch for as current reads near, however far it lies.
    @Test func aStalePhoneFixReadsNear() {
        let old = PresenceAnswer(pingID: UUID(), fix: fix(north: 0, at: -60))
        #expect(old.verdict(watch: fix(north: 5000), at: arrival) == .near)
        // The same fix, vouched for now by a phone whose engine is paused, counts.
        let paused = PresenceAnswer(pingID: UUID(), fix: fix(north: 0, at: -60), validAt: t0)
        #expect(paused.verdict(watch: fix(north: 5000), at: arrival) == .far)
        // Valid 31 s before the arrival is too old; 30 s still counts.
        let edge = PresenceAnswer(pingID: UUID(), fix: fix(north: 0, at: -26), validAt: t0.addingTimeInterval(-25))
        #expect(edge.verdict(watch: fix(north: 5000, at: -25), at: arrival) == .far)
        let past = PresenceAnswer(pingID: UUID(), fix: fix(north: 0, at: -26), validAt: t0.addingTimeInterval(-26))
        #expect(past.verdict(watch: fix(north: 5000, at: -26), at: arrival) == .near)
    }

    @Test func anOldWatchFixReadsNear() {
        let phone = PresenceAnswer(pingID: UUID(), fix: fix(north: 0, at: 4), validAt: t0.addingTimeInterval(4))
        #expect(phone.verdict(watch: fix(north: 5000, at: -26), at: arrival) == .near)
        #expect(phone.verdict(watch: fix(north: 5000, at: -25), at: arrival) == .far)
    }

    /// Driving at 30 m/s with the phone, fixes 8 s apart are 240 m apart: the time margin keeps that near.
    @Test func aDriveWithFixesEightSecondsApartReadsNear() {
        let phone = PresenceAnswer(pingID: UUID(), fix: fix(north: 0, at: -8))
        #expect(phone.verdict(watch: fix(north: 240), at: arrival) == .near)
        // Without the time margin the same gap would read far.
        let sameTime = PresenceAnswer(pingID: UUID(), fix: fix(north: 0))
        #expect(sameTime.verdict(watch: fix(north: 240), at: arrival) == .far)
        // 8 s apart, far needs more than 150 + 10 + 10 + 320 m.
        #expect(phone.verdict(watch: fix(north: 489), at: arrival) == .near)
        #expect(phone.verdict(watch: fix(north: 495), at: arrival) == .far)
    }

    /// The phone answers with the newer of its recorded point and Core Location's last fix.
    @Test func theNewestUsableFixIsChosen() {
        let older = fix(north: 0)
        var newer = fix(north: 500)
        newer.timestamp = older.timestamp.addingTimeInterval(60)
        var unusable = fix(north: 900, accuracy: -1)
        unusable.timestamp = older.timestamp.addingTimeInterval(120)
        #expect(PresenceAnswer.Fix.newest(older, newer) == newer)
        #expect(PresenceAnswer.Fix.newest(newer, older) == newer)
        #expect(PresenceAnswer.Fix.newest(older, unusable) == older)
        #expect(PresenceAnswer.Fix.newest(nil, older) == older)
        #expect(PresenceAnswer.Fix.newest(nil, nil) == nil)
    }

    @Test func nearWhenEitherSideHasNoUsableFix() {
        #expect(PresenceAnswer(pingID: UUID(), fix: nil).verdict(watch: fix(north: 5000), at: arrival) == .near)
        #expect(PresenceAnswer(pingID: UUID(), fix: fix(north: 0)).verdict(watch: nil, at: arrival) == .near)
        let unknown = PresenceAnswer(pingID: UUID(), fix: fix(north: 0, accuracy: -1))
        #expect(unknown.verdict(watch: fix(north: 5000), at: arrival) == .near)
        let phone = PresenceAnswer(pingID: UUID(), fix: fix(north: 0))
        #expect(phone.verdict(watch: fix(north: 5000, accuracy: -1), at: arrival) == .near)
        #expect(PresenceAnswer(pingID: UUID(), fix: nil).distance(watch: fix(north: 0)) == nil)
    }

    /// The phone answers first, with its fix, then publishes its context; one line, with no position.
    @Test func thePhoneAnswersThePingThenPublishesItsContext() async throws {
        let h = try await ReceiverHarness()
        let log = RecordingLog()
        let link = h.link
        let publisher = PhoneContextPublisher(send: { try link.send($0, pending: 0) })
        let receiver = PhoneWatchReceiver(sink: h.phone.sink, publisher: publisher, installs: h.installs, diagnostics: log)
        let answers = SentAnswers()
        receiver.setPresenceAnswerSender { ping in
            let answer = PresenceAnswer(pingID: ping.id, fix: fix(north: 0))
            answers.add(answer, contextsSent: link.sent.count)
            return answer
        }
        let ping = PresencePing(sentAt: Date(timeIntervalSince1970: 1_781_604_010))
        receiver.deliver(.presencePing(ping))
        receiver.finishInbox()
        await receiver.run(zones: [])
        #expect(answers.all.map(\.answer.pingID) == [ping.id])
        // The launch context went out before the answer; the answer's context after it.
        #expect(answers.all.map(\.contextsSent) == [1])
        #expect(h.link.sent.count == 2)
        let line = try #require(log.events.first { $0.fields["direction"] == .string("presence_ping") })
        #expect(line.fields["answered"] == .bool(true))
        #expect(line.fields["phone_fix"] == .bool(true))
        #expect(line.fields["lat"] == nil && line.fields["lon"] == nil)
    }

    /// The dictionary exactly as `WatchLink` sends it, by message or transfer: the ping with the watch's send stamp.
    /// The phone takes it, answers it and publishes a fresh context.
    @Test func theStampedPingTheWatchSendsIsAnswered() async throws {
        let ping = PresencePing(sentAt: Date(timeIntervalSince1970: 1_781_604_010))
        var sent = WatchErase.stamped(ping.userInfo)
        #expect(Set(sent.keys) == [PresencePing.key, PresencePing.sentAtKey, WatchErase.sentAtKey])
        let received = try #require(PresencePing(userInfo: sent))
        #expect(received == ping)
        sent["other"] = 1
        #expect(PresencePing(userInfo: sent) == nil)

        let h = try await ReceiverHarness()
        let link = h.link
        let publisher = PhoneContextPublisher(send: { try link.send($0, pending: 0) })
        let receiver = PhoneWatchReceiver(sink: h.phone.sink, publisher: publisher, installs: h.installs)
        let answers = SentAnswers()
        receiver.setPresenceAnswerSender { ping in
            let answer = PresenceAnswer(pingID: ping.id, fix: nil)
            answers.add(answer, contextsSent: link.sent.count)
            return answer
        }
        receiver.deliver(.presencePing(received))
        receiver.finishInbox()
        await receiver.run(zones: [])
        #expect(answers.all.map(\.answer.pingID) == [ping.id])
        #expect(h.link.sent.count == 2)
    }

    /// A ping without the watch's send stamp is still taken, and the stamp never stands in for the ping's own send time.
    @Test func theSendStampIsOptionalAndNeverReplacesTheSendTime() {
        let ping = PresencePing(sentAt: Date(timeIntervalSince1970: 1_781_604_010))
        #expect(PresencePing(userInfo: ping.userInfo) == ping)
        var unsent = WatchErase.stamped(ping.userInfo)
        unsent.removeValue(forKey: PresencePing.sentAtKey)
        #expect(PresencePing(userInfo: unsent) == nil)
    }

    /// The send, the context and the diagnostics line all happen inside the injected background-time closure.
    @Test func theWholeAnswerRunsInsideTheHeldTime() async throws {
        let h = try await ReceiverHarness()
        let inside = Mutex(false)
        let seen = Mutex<[String]>([])
        @Sendable func note(_ what: String) { seen.withLock { $0.append("\(what) \(inside.withLock { $0 } ? "inside" : "outside")") } }
        let log = InsideLog { note("diagnostics") }
        let link = h.link
        let publisher = PhoneContextPublisher(send: { context in
            note("context")
            return try link.send(context, pending: 0)
        })
        let receiver = PhoneWatchReceiver(
            sink: h.phone.sink, publisher: publisher, installs: h.installs, diagnostics: log,
            holdTime: { body in
                inside.withLock { $0 = true }
                await body()
                inside.withLock { $0 = false }
            })
        receiver.setPresenceAnswerSender { ping in
            note("send")
            return PresenceAnswer(pingID: ping.id, fix: nil)
        }
        receiver.deliver(.presencePing(PresencePing(sentAt: Date(timeIntervalSince1970: 1_781_604_010))))
        receiver.finishInbox()
        await receiver.run(zones: [])
        // The launch context goes out first, outside the grant; everything the ping causes is inside it.
        #expect(seen.withLock { $0 } == ["context outside", "send inside", "context inside", "diagnostics inside"])
        #expect(!inside.withLock { $0 })
    }

    @Test func aFailedAnswerStillPublishesTheContext() async throws {
        let h = try await ReceiverHarness()
        let log = RecordingLog()
        let link = h.link
        let publisher = PhoneContextPublisher(send: { try link.send($0, pending: 0) })
        let receiver = PhoneWatchReceiver(sink: h.phone.sink, publisher: publisher, installs: h.installs, diagnostics: log)
        receiver.setPresenceAnswerSender { _ in throw ScriptedFailure() }
        receiver.deliver(.presencePing(PresencePing(sentAt: Date(timeIntervalSince1970: 1_781_604_010))))
        receiver.finishInbox()
        await receiver.run(zones: [])
        #expect(h.link.sent.count == 2)
        let line = try #require(log.events.first { $0.fields["direction"] == .string("presence_ping") })
        #expect(line.fields["answered"] == .bool(false))
        #expect(line.fields["answer_error"] != nil)
    }
}

/// Calls `onPresencePing` for each presence ping line, so a test can see where in time it was written.
final class InsideLog: DiagnosticsLog {
    private let onPresencePing: @Sendable () -> Void

    init(onPresencePing: @escaping @Sendable () -> Void) { self.onPresencePing = onPresencePing }

    func record(_ event: DiagnosticsEvent) {
        if event.fields["direction"] == .string("presence_ping") { onPresencePing() }
    }
}

/// The answers a test sender handed over, with how many contexts the phone had sent by then.
final class SentAnswers: Sendable {
    private let sent = Mutex<[(answer: PresenceAnswer, contextsSent: Int)]>([])
    var all: [(answer: PresenceAnswer, contextsSent: Int)] { sent.withLock { $0 } }
    func add(_ answer: PresenceAnswer, contextsSent: Int) { sent.withLock { $0.append((answer, contextsSent)) } }
}

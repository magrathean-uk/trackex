import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// Synthetic positions only: a fix `metres` north of an arbitrary origin.
private func fix(north metres: Double, accuracy: Double = 10) -> PresenceAnswer.Fix {
    let metresPerDegree = 2 * Double.pi * Contract.earthRadiusMetres / 360
    return PresenceAnswer.Fix(
        latitude: 10 + metres / metresPerDegree, longitude: 20, horizontalAccuracy: accuracy,
        timestamp: Date(timeIntervalSince1970: 1_781_604_000))
}

/// The phone's answer to a presence ping: its dictionary, and the verdict that says whether the phone is near.
@Suite struct PresenceAnswerTests {
    @Test func theAnswerRoundTripsWithAndWithoutAFix() {
        let id = UUID()
        let bare = PresenceAnswer(pingID: id, fix: nil)
        #expect(PresenceAnswer(userInfo: bare.userInfo) == bare)
        let full = PresenceAnswer(pingID: id, fix: fix(north: 0))
        #expect(PresenceAnswer(userInfo: full.userInfo) == full)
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

    @Test func nearWithinOneHundredAndFiftyMetresPlusBothAccuracies() {
        let phone = PresenceAnswer(pingID: UUID(), fix: fix(north: 0))
        #expect(phone.verdict(watch: fix(north: 150)) == .near)
        #expect(phone.verdict(watch: fix(north: 165)) == .near)
        #expect(phone.verdict(watch: fix(north: 175)) == .far)
        #expect(phone.verdict(watch: fix(north: 300)) == .far)
        #expect(phone.verdict(watch: fix(north: 300, accuracy: 150)) == .near)
        #expect(abs((phone.distance(watch: fix(north: 300)) ?? 0) - 300) < 1)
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
        #expect(PresenceAnswer(pingID: UUID(), fix: nil).verdict(watch: fix(north: 5000)) == .near)
        #expect(PresenceAnswer(pingID: UUID(), fix: fix(north: 0)).verdict(watch: nil) == .near)
        #expect(PresenceAnswer(pingID: UUID(), fix: fix(north: 0, accuracy: -1)).verdict(watch: fix(north: 5000)) == .near)
        #expect(PresenceAnswer(pingID: UUID(), fix: fix(north: 0)).verdict(watch: fix(north: 5000, accuracy: -1)) == .near)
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
        await receiver.run(zones: nil)
        #expect(answers.all.map(\.answer.pingID) == [ping.id])
        // The launch context went out before the answer; the answer's context after it.
        #expect(answers.all.map(\.contextsSent) == [1])
        #expect(h.link.sent.count == 2)
        let line = try #require(log.events.first { $0.fields["direction"] == .string("presence_ping") })
        #expect(line.fields["answered"] == .bool(true))
        #expect(line.fields["phone_fix"] == .bool(true))
        #expect(line.fields["lat"] == nil && line.fields["lon"] == nil)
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
        await receiver.run(zones: nil)
        #expect(h.link.sent.count == 2)
        let line = try #require(log.events.first { $0.fields["direction"] == .string("presence_ping") })
        #expect(line.fields["answered"] == .bool(false))
        #expect(line.fields["answer_error"] != nil)
    }
}

/// The answers a test sender handed over, with how many contexts the phone had sent by then.
final class SentAnswers: Sendable {
    private let sent = Mutex<[(answer: PresenceAnswer, contextsSent: Int)]>([])
    var all: [(answer: PresenceAnswer, contextsSent: Int)] { sent.withLock { $0 } }
    func add(_ answer: PresenceAnswer, contextsSent: Int) { sent.withLock { $0.append((answer, contextsSent)) } }
}

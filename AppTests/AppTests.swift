import Foundation
import Testing
import TrackexCore
import TrackexTracking
import TrackexWatchSync
import WatchConnectivity
@testable import Trackex

private func tempDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("trackex-apptests-\(UUID().uuidString)")
}

private func watchPoint(_ seconds: Int) -> Point {
    Point(
        timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(seconds)), utcOffsetMinutes: 0,
        latitude: 51.5, longitude: -0.1, altitude: nil, horizontalAccuracy: 10, speed: 1, course: -1, source: .watch)
}

private func batch(_ install: UUID, _ seq: Int) -> WatchBatch {
    WatchBatch(installID: install, seq: seq, points: [watchPoint(seq)])
}

private final class RecordingLog: DiagnosticsLog {
    private let events = Locked<[DiagnosticsEvent]>([])
    func record(_ event: DiagnosticsEvent) { events.mutate { $0.append(event) } }
    var all: [DiagnosticsEvent] { events.value }
}

private final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.lock(); defer { lock.unlock() }; return stored }
    func mutate(_ change: (inout T) -> Void) { lock.lock(); change(&stored); lock.unlock() }
}

private struct MemoryInstallIDs: InstallIDStoring {
    let box = Locked<UUID?>(nil)
    func load() -> UUID? { box.value }
    func save(_ id: UUID) { box.mutate { $0 = id } }
}

private struct Failing: Error {}

private func makeReceiver(
    sink: any PointSink, ids: MemoryInstallIDs, log: RecordingLog, sent: Locked<[PhoneContext]>,
    state: ArrivalState = .foreground, failSend: Bool = false, failing: Locked<Bool>? = nil
) -> PilotWatchReceiver {
    PilotWatchReceiver(
        sink: sink,
        settings: { PhoneContextSettings(zones: [], mode: .a, staleAfterSeconds: 300, configVersion: 1) },
        installIDs: ids, diagnostics: log, classifier: { state },
        send: { context in
            if failSend || failing?.value == true { throw Failing() }
            sent.mutate { $0.append(context) }
        })
}

@Suite struct FileQueueTests {
    @Test func acknowledgesContiguouslyAndHoldsAGap() async throws {
        let sink = try FileQueuePointSink(directory: tempDirectory())
        let install = UUID()
        let r2 = try await sink.commit(batch(install, 2).points, origin: .watch(batch(install, 2).key), endOfStream: false)
        #expect(r2.ackedSeq == 0)
        let r1 = try await sink.commit(batch(install, 1).points, origin: .watch(batch(install, 1).key), endOfStream: false)
        #expect(r1.ackedSeq == 2)
        let again = try await sink.commit(batch(install, 1).points, origin: .watch(batch(install, 1).key), endOfStream: false)
        #expect(again.repeatedBatch && again.stored == 0 && again.ackedSeq == 2)
    }

    @Test func ackSurvivesARestart() async throws {
        let dir = tempDirectory()
        let install = UUID()
        let first = try FileQueuePointSink(directory: dir)
        _ = try await first.commit(batch(install, 1).points, origin: .watch(batch(install, 1).key), endOfStream: false)
        let second = try FileQueuePointSink(directory: dir)
        #expect(try await second.ackedSeq(installID: install) == 1)
    }

    @Test func aFailedWriteLeavesTheBatchUnacknowledged() async throws {
        let dir = tempDirectory()
        let sink = try FileQueuePointSink(directory: dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        let install = UUID()
        await #expect(throws: (any Error).self) {
            _ = try await sink.commit(batch(install, 1).points, origin: .watch(batch(install, 1).key), endOfStream: false)
        }
        #expect(try await sink.ackedSeq(installID: install) == 0)
    }

    @Test func phonePointsGoToTheQueueWithoutAnAck() async throws {
        let dir = tempDirectory()
        let sink = try FileQueuePointSink(directory: dir)
        var point = watchPoint(1)
        point.source = .phone
        let receipt = try await sink.commit([point], origin: .phone, endOfStream: false)
        #expect(receipt.stored == 1 && receipt.ackedSeq == nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.contains { $0.hasPrefix("phone-") && $0.hasSuffix(".jsonl") })
    }
}

@Suite struct ReceiverTests {
    @Test func commitsThenPublishesAckAndPersistsInstallID() async throws {
        let sink = try FileQueuePointSink(directory: tempDirectory())
        let ids = MemoryInstallIDs(), log = RecordingLog(), sent = Locked<[PhoneContext]>([])
        let receiver = makeReceiver(sink: sink, ids: ids, log: log, sent: sent, state: .notRunning)
        let install = UUID()
        let ok = await receiver.receive(payload: try WatchPayloadCodec.encode(batch(install, 1)))
        #expect(ok)
        #expect(sent.value.last?.ack == WatchAck(installID: install, ackedSeq: 1))
        #expect(ids.load() == install)
        let transfer = try #require(log.all.first { $0.kind == .transfer })
        #expect(transfer.fields["app_state"] == .string("not_running"))
        #expect(transfer.fields["committed"] == .bool(true))
        #expect(transfer.fields["seq"] == .int(1))
    }

    @Test func aLaunchRepublishKeepsTheAckOfThePersistedInstall() async throws {
        let dir = tempDirectory()
        let install = UUID()
        let ids = MemoryInstallIDs(), log = RecordingLog(), first = Locked<[PhoneContext]>([])
        let one = makeReceiver(sink: try FileQueuePointSink(directory: dir), ids: ids, log: log, sent: first)
        await one.receive(payload: try WatchPayloadCodec.encode(batch(install, 1)))
        let relaunched = Locked<[PhoneContext]>([])
        let two = makeReceiver(sink: try FileQueuePointSink(directory: dir), ids: ids, log: log, sent: relaunched)
        await two.launch()
        #expect(relaunched.value.last?.ack == WatchAck(installID: install, ackedSeq: 1))
    }

    @Test func aLaunchWithNothingCommittedPublishesANullAck() async throws {
        let sent = Locked<[PhoneContext]>([])
        let receiver = makeReceiver(
            sink: try FileQueuePointSink(directory: tempDirectory()), ids: MemoryInstallIDs(), log: RecordingLog(), sent: sent)
        await receiver.launch()
        #expect(sent.value.count == 1 && sent.value[0].ack == nil)
    }

    @Test func aMalformedPayloadIsNotCommittedOrAcknowledged() async throws {
        let sent = Locked<[PhoneContext]>([]), log = RecordingLog()
        let receiver = makeReceiver(
            sink: try FileQueuePointSink(directory: tempDirectory()), ids: MemoryInstallIDs(), log: log, sent: sent)
        let ok = await receiver.receive(payload: Data("{}".utf8))
        #expect(!ok && sent.value.isEmpty)
        let transfer = try #require(log.all.first { $0.kind == .transfer })
        #expect(transfer.fields["committed"] == .bool(false) && transfer.fields["error"] != nil)
    }

    @Test func aFailedPublishAfterTheCommitStillLogsCommittedTrueAndTheRepeatRepairsIt() async throws {
        let dir = tempDirectory()
        let install = UUID(), ids = MemoryInstallIDs(), log = RecordingLog()
        let failing = makeReceiver(
            sink: try FileQueuePointSink(directory: dir), ids: ids, log: log, sent: Locked([]), failSend: true)
        let body = try WatchPayloadCodec.encode(batch(install, 1))
        #expect(await failing.receive(payload: body))
        let first = try #require(log.all.last { $0.kind == .transfer })
        #expect(first.fields["committed"] == .bool(true) && first.fields["seq"] == .int(1))
        #expect(first.fields["install_id"] == .string(install.uuidString) && first.fields["timestamps"] != nil)
        #expect(log.all.contains {
            $0.kind == .heartbeat && $0.fields["failed"] == .bool(true) && $0.fields["op"] == .string("receive_publish")
        })
        #expect(await failing.currentStatus().lastError?.hasPrefix("receive_publish: ") == true)
        let sent = Locked<[PhoneContext]>([])
        let healthy = makeReceiver(sink: try FileQueuePointSink(directory: dir), ids: ids, log: log, sent: sent)
        #expect(await healthy.receive(payload: body))
        #expect(sent.value.last?.ack == WatchAck(installID: install, ackedSeq: 1))
        let repeated = try #require(log.all.last { $0.kind == .transfer })
        #expect(repeated.fields["committed"] == .bool(false))
    }

    @Test func aFailedPublishLeavesTheLastHeartbeatAndShowsTheError() async throws {
        let log = RecordingLog(), failing = Locked(false)
        let receiver = makeReceiver(
            sink: try FileQueuePointSink(directory: tempDirectory()), ids: MemoryInstallIDs(), log: log, sent: Locked([]),
            failing: failing)
        await receiver.publish()
        let delivered = try #require(await receiver.currentStatus().lastHeartbeat)
        #expect(await receiver.currentStatus().lastError == nil)
        failing.mutate { $0 = true }
        await receiver.publish()
        let failed = await receiver.currentStatus()
        #expect(failed.lastHeartbeat == delivered)
        #expect(failed.lastError?.hasPrefix("publish: ") == true)
        #expect(log.all.last?.fields["op"] == .string("publish") && log.all.last?.fields["failed"] == .bool(true))
        await receiver.launch()
        #expect(await receiver.currentStatus().lastHeartbeat == delivered)
        #expect(await receiver.currentStatus().lastError?.hasPrefix("launch: ") == true)
        failing.mutate { $0 = false }
        await receiver.publish()
        let healed = await receiver.currentStatus()
        #expect(healed.lastError == nil && healed.lastHeartbeat.map { $0 >= delivered } == true)
    }

    @Test func theLaunchRepublishWaitsForSessionActivation() {
        let link = WatchConnectivityLink(watchLogDirectory: tempDirectory())
        let calls = Locked<Int>(0)
        link.setOnActivated { calls.mutate { $0 += 1 } }
        link.handleActivation(.notActivated)
        link.handleActivation(.inactive)
        #expect(calls.value == 0)
        link.handleActivation(.activated)
        #expect(calls.value == 1)
    }

    @Test func watchContextShowsInStatus() async throws {
        let receiver = makeReceiver(
            sink: try FileQueuePointSink(directory: tempDirectory()), ids: MemoryInstallIDs(), log: RecordingLog(), sent: Locked([]))
        let body = try WatchPayloadCodec.encode(WatchContext(installID: UUID(), state: .zoneSleep, lastSeq: 4))
        await receiver.receive(watchContext: body)
        let status = await receiver.currentStatus()
        #expect(status.watchState == .zoneSleep && status.watchLastSeq == 4)
    }
}

@Suite struct ArrivalTests {
    private let start = Date(timeIntervalSince1970: 1000)

    @Test func aBackgroundLaunchDeliveryBeforeActivationIsNotRunning() {
        let c = ArrivalClassifier(launchReason: .background, processStart: start, hasBeenActive: false)
        #expect(c.classify(now: start.addingTimeInterval(2), isActive: false) == .notRunning)
    }

    @Test func aLateDeliveryAfterABackgroundLaunchIsBackground() {
        let c = ArrivalClassifier(launchReason: .background, processStart: start, hasBeenActive: false)
        #expect(c.classify(now: start.addingTimeInterval(600), isActive: false) == .background)
    }

    @Test func aUserLaunchIsNeverNotRunning() {
        let c = ArrivalClassifier(launchReason: .user, processStart: start, hasBeenActive: false)
        #expect(c.classify(now: start.addingTimeInterval(1), isActive: true) == .foreground)
    }

    @Test func afterActivationAnEarlyDeliveryIsRunning() {
        let c = ArrivalClassifier(launchReason: .location, processStart: start, hasBeenActive: true)
        #expect(c.classify(now: start.addingTimeInterval(1), isActive: false) == .background)
    }
}

@Suite struct SettingsTests {
    private func defaults() -> UserDefaults {
        let name = "trackex-apptests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test func clampsTheThresholdAndBumpsTheVersionOnContextChanges() {
        let store = PilotSettingsStore(defaults: defaults())
        #expect(store.update { $0.staleAfterSeconds = 5 }.staleAfterSeconds == 30)
        #expect(store.update { $0.staleAfterSeconds = 99_999 }.staleAfterSeconds == 3600)
        let before = store.current.configVersion
        #expect(store.update { $0.phase = 3 }.configVersion == before)
        #expect(store.update { $0.mode = .b }.configVersion == before + 1)
    }

    @Test func persistsAcrossInstances() throws {
        let d = defaults()
        let zone = try #require(PilotSettings.validZone(latitude: 51.5, longitude: -0.1, radius: 120))
        PilotSettingsStore(defaults: d).update { $0.testZone = zone; $0.mode = .b; $0.staleAfterSeconds = 90 }
        let s = PilotSettingsStore(defaults: d).current
        #expect(s.testZone == zone && s.mode == .b && s.staleAfterSeconds == 90)
        #expect(s.contextSettings.zones == [zone])
    }

    @Test func rejectsAnInvalidZone() {
        #expect(PilotSettings.validZone(latitude: 91, longitude: 0, radius: 100) == nil)
        #expect(PilotSettings.validZone(latitude: 0, longitude: 181, radius: 100) == nil)
        #expect(PilotSettings.validZone(latitude: 0, longitude: 0, radius: 9) == nil)
        #expect(PilotSettings.validZone(latitude: 0, longitude: 0, radius: 5001) == nil)
    }

    @Test func heartbeatIsAThirdOfTheThresholdWithAFloor() {
        var s = PilotSettings()
        s.staleAfterSeconds = 300
        #expect(s.heartbeatSeconds == 100)
        s.staleAfterSeconds = 30
        #expect(s.heartbeatSeconds == 10)
    }
}

@Suite @MainActor struct ExitInBackgroundTests {
    @Test func terminatesOnlyWhenArmedAndInTheBackground() async throws {
        let ended = Locked(0), recorded = Locked(0)
        let exit = ExitInBackground(
            delay: .milliseconds(20), record: { recorded.mutate { $0 += 1 } }, terminate: { ended.mutate { $0 += 1 } })
        exit.appDidEnterBackground()
        try await Task.sleep(for: .milliseconds(80))
        #expect(ended.value == 0)
        exit.arm()
        exit.appDidEnterBackground()
        try await Task.sleep(for: .milliseconds(120))
        #expect(ended.value == 1 && recorded.value == 1)
    }

    @Test func returningToTheForegroundCancelsIt() async throws {
        let ended = Locked(0)
        let exit = ExitInBackground(delay: .milliseconds(60), record: {}, terminate: { ended.mutate { $0 += 1 } })
        exit.arm()
        exit.appDidEnterBackground()
        exit.appDidBecomeActive()
        try await Task.sleep(for: .milliseconds(150))
        #expect(ended.value == 0)
    }

    @Test func disarmingCancelsIt() async throws {
        let ended = Locked(0)
        let exit = ExitInBackground(delay: .milliseconds(60), record: {}, terminate: { ended.mutate { $0 += 1 } })
        exit.arm()
        exit.appDidEnterBackground()
        exit.disarm()
        try await Task.sleep(for: .milliseconds(150))
        #expect(ended.value == 0 && !exit.isArmed)
    }
}

@Suite struct BuildInfoTests {
    @Test func readsBuildAndCommitFromTheBundle() {
        let identity = BuildInfo.identity()
        #expect(identity.device == .phone && !identity.buildNumber.isEmpty && !identity.commit.isEmpty)
    }
}

import CoreImage
import Foundation
import SwiftUI
import Testing
import TrackexCore
import TrackexHistory
import TrackexHubClient
import TrackexStore
import TrackexWatchSync
@testable import Trackex

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.lock(); defer { lock.unlock() }; return stored }
    func mutate(_ change: (inout T) -> Void) { lock.lock(); change(&stored); lock.unlock() }
}

func freshDefaults() -> UserDefaults {
    let name = "trackex-apptests-\(UUID().uuidString)"
    let d = UserDefaults(suiteName: name)!
    d.removePersistentDomain(forName: name)
    return d
}

/// A hub that only reports a pairing state; every network call fails as not paired.
struct ScriptedHub: HubAPI {
    let state: PairingState
    func pairingState() async -> PairingState { state }
    func pair(_ invitation: HubInvitation, deviceName: String) async throws -> HubCredential { throw HubError.notPaired }
    func rotate() async throws -> HubCredential { throw HubError.notPaired }
    func revoke() async throws { throw HubError.notPaired }
    func ingest(_ points: [Point], identity: UploadIdentity) async throws { throw HubError.notPaired }
    func days(from start: LocalDay, to end: LocalDay, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<DaysPage> { throw HubError.notPaired }
    func day(_ date: LocalDay, cursor: String?, ifNoneMatch: String?) async throws -> HubResult<DayDetailPage> {
        throw HubError.notPaired
    }
    func tracks(period: TrackPeriod, level: Int, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<TracksPage> { throw HubError.notPaired }
    func deleteDay(_ date: LocalDay) async throws -> Int { throw HubError.notPaired }
    func deleteArea(_ circle: ZoneCircle) async throws -> Int { throw HubError.notPaired }
    func deleteKeys(source: PointSource, run: String, timestamps: [Date]) async throws -> DeleteKeysReply {
        throw HubError.notPaired
    }
}

let credential = HubCredential(
    hubURL: URL(string: "https://10.8.0.1:8443")!, tlsPin: String(repeating: "a", count: 64), deviceID: UUID(),
    expiresAt: Date(timeIntervalSince1970: 1_900_000_000))
private let paired = PairingState.paired(credential)

@Suite @MainActor struct ShellRouteTests {
    @Test func showsTheOnboardingRootWhenUnpaired() async {
        let router = ShellRouter(hub: ScriptedHub(state: .unpaired), defaults: freshDefaults())
        #expect(router.route == .loading)
        await router.refresh()
        #expect(router.route == .onboarding)
        #expect(SettingsText.pairing(router.pairing) == "Not paired" && SettingsText.hubAddress(router.pairing) == "Not set")
    }

    @Test func aLostPairingAfterOnboardingKeepsTheMainRootAndSaysWhy() async {
        let defaults = freshDefaults()
        defaults.set(true, forKey: ShellRouter.finishedKey)
        let unpaired = ShellRouter(hub: ScriptedHub(state: .unpaired), defaults: defaults)
        await unpaired.refresh()
        #expect(unpaired.route == .main && unpaired.pairingLoss == .notPaired && !unpaired.isPaired)
        let refused = ShellRouter(
            hub: ScriptedHub(state: .unpaired), defaults: defaults, connection: { .rePairRequired(credential) })
        await refused.refresh()
        #expect(refused.route == .main && refused.pairingLoss == .expiredOrRevoked && refused.pairing == .unpaired)
        let working = ShellRouter(hub: ScriptedHub(state: paired), defaults: defaults)
        await working.refresh()
        #expect(working.route == .main && working.pairingLoss == nil && working.isPaired)
    }

    @Test func aChangedCertificateShowsUntilTheHubAnswersWithItsOwnAgain() async {
        let current = Locked(HubConnectionState.certificateChanged(credential))
        let router = ShellRouter(
            hub: ScriptedHub(state: paired), defaults: freshDefaults(), connection: { current.value })
        await router.refresh()
        #expect(router.pairingLoss == .certificateChanged && router.isPaired)
        current.mutate { $0 = .paired(credential) }
        await router.refresh()
        #expect(router.pairingLoss == nil && router.isPaired)
    }

    @Test func staysInOnboardingUntilTheImportStepIsFinished() async {
        let defaults = freshDefaults()
        let router = ShellRouter(hub: ScriptedHub(state: paired), defaults: defaults)
        await router.refresh()
        #expect(router.route == .onboarding)
        router.finishOnboarding()
        #expect(router.route == .main)
        let relaunched = ShellRouter(hub: ScriptedHub(state: paired), defaults: defaults)
        await relaunched.refresh()
        #expect(relaunched.route == .main)
        #expect(SettingsText.hubAddress(relaunched.pairing) == "https://10.8.0.1:8443")
    }
}

@Suite struct InvitationInputTests {
    private let line = #"{"hub_url":"https://10.8.0.1:8443","tls_pin":""#
        + String(repeating: "9f", count: 32) + #"","code":"Q2hhbmdlTWVJbkFUZXN0MDE","expires_at":"2026-06-16T11:00:00Z"}"#
    private let before = Date(timeIntervalSince1970: 1_780_000_000) // 2026-05-28

    @Test func parsesAPastedLineWithSurroundingWhitespace() throws {
        let invitation = try InvitationInput.parse("  \n\(line)\n", now: before)
        #expect(invitation.hubURL.absoluteString == "https://10.8.0.1:8443" && invitation.code == "Q2hhbmdlTWVJbkFUZXN0MDE")
    }

    @Test func refusesEmptyMalformedAndExpiredInvitations() {
        #expect(throws: InvitationInput.Failure.empty) { try InvitationInput.parse("  \n", now: before) }
        #expect(throws: InvitationInput.Failure.unreadable) { try InvitationInput.parse("trackex", now: before) }
        let http = line.replacingOccurrences(of: "https://", with: "http://")
        #expect(throws: InvitationInput.Failure.unreadable) { try InvitationInput.parse(http, now: before) }
        #expect(throws: InvitationInput.Failure.expired) {
            try InvitationInput.parse(line, now: Date(timeIntervalSince1970: 1_790_000_000))
        }
    }

    @Test func readsTheInvitationFromAQRCodePicture() async throws {
        let filter = try #require(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data(line.utf8), forKey: "inputMessage")
        let code = try #require(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let png = try #require(CIContext().pngRepresentation(of: code, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()))
        #expect(try await invitationChoice(inPhoto: png) == .one(line))
    }

    @Test func aPictureWithoutACodeIsRefused() async throws {
        let blank = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
        let png = try #require(CIContext().pngRepresentation(of: blank, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()))
        #expect(try await invitationChoice(inPhoto: png) == .none)
        await #expect(throws: InvitationInput.Failure.noCode) { try await invitationChoice(inPhoto: Data("not an image".utf8)) }
    }
}

/// What pairing from a photo makes of these bytes: read from a file, as the picked photo is.
func invitationChoice(inPhoto photo: Data) async throws -> InvitationCandidates.Choice {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("invitation-test-\(UUID().uuidString)")
    try photo.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    return try await InvitationPhoto.choose(fromFileAt: file)
}

@Suite struct ZonesExportTests {
    @Test func writesTheDayCheckZonesFile() throws {
        let circle = ZoneCircle(centre: Coordinate(latitude: 51.5, longitude: -0.25), radiusMetres: 150)
        let text = String(bytes: try ZonesExport.data([circle]), encoding: .utf8)
        #expect(text == #"{"zones":[{"lat":51.5,"lon":-0.25,"radius_m":150}]}"#)
        #expect(String(bytes: try ZonesExport.data([]), encoding: .utf8) == #"{"zones":[]}"#)
    }

    @Test func refusesMoreZonesThanTheSchemaAllows() {
        let circle = ZoneCircle(centre: Coordinate(latitude: 0, longitude: 0), radiusMetres: 100)
        #expect(throws: ZonesExport.Failure.tooMany(101)) { try ZonesExport.data(Array(repeating: circle, count: 101)) }
    }
}

@Suite struct InstallIdentityTests {
    @Test func persistsOneUUIDAndReplacesAnInvalidOne() {
        let defaults = freshDefaults()
        let first = InstallIdentity.load(defaults: defaults)
        #expect(UUID(uuidString: first) != nil && InstallIdentity.load(defaults: defaults) == first)
        defaults.set("garbage", forKey: InstallIdentity.key)
        let replaced = InstallIdentity.load(defaults: defaults)
        #expect(replaced != "garbage" && UUID(uuidString: replaced) != nil)
    }
}

@Suite struct BearerRotationTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func dueFirstThenOnceAWeekAfterASuccess() {
        let rotation = BearerRotation(defaults: freshDefaults())
        #expect(rotation.isDue(now: start))
        rotation.noteAttempt(at: start)
        rotation.noteSuccess(at: start)
        #expect(!rotation.isDue(now: start.addingTimeInterval(6 * 24 * 3600)))
        #expect(rotation.isDue(now: start.addingTimeInterval(7 * 24 * 3600)))
    }

    @Test func aDefiniteFailureIsRetriedAfterAnHourNotOnEveryOpening() {
        let rotation = BearerRotation(defaults: freshDefaults())
        rotation.noteAttempt(at: start)
        #expect(!rotation.isDue(now: start.addingTimeInterval(60)))
        #expect(!rotation.isDue(now: start.addingTimeInterval(59 * 60)))
        #expect(rotation.isDue(now: start.addingTimeInterval(3600)))
    }

    @Test func anUnconfirmedCallIsRetriedEveryTenMinutesUntilOneSucceeds() {
        let rotation = BearerRotation(defaults: freshDefaults())
        rotation.noteAttempt(at: start)
        rotation.noteSuccess(at: start)
        let later = start.addingTimeInterval(8 * 24 * 3600)
        rotation.noteAttempt(at: later)
        rotation.noteUnconfirmed()
        #expect(rotation.isUnconfirmed)
        #expect(!rotation.isDue(now: later.addingTimeInterval(9 * 60)))
        #expect(rotation.isDue(now: later.addingTimeInterval(10 * 60)))
        rotation.noteAttempt(at: later.addingTimeInterval(10 * 60))
        rotation.noteSuccess(at: later.addingTimeInterval(10 * 60))
        #expect(!rotation.isUnconfirmed)
        #expect(!rotation.isDue(now: later.addingTimeInterval(3 * 3600)))
    }

    @Test func aNewPairingCountsAsFreshAndRemovingItClearsTheRecord() {
        let defaults = freshDefaults()
        let rotation = BearerRotation(defaults: defaults)
        rotation.noteAttempt(at: start)
        rotation.noteUnconfirmed()
        rotation.notePaired(at: start.addingTimeInterval(60))
        #expect(!rotation.isUnconfirmed && !rotation.isDue(now: start.addingTimeInterval(120)))
        rotation.forget()
        #expect(defaults.object(forKey: BearerRotation.successKey) == nil)
        #expect(defaults.object(forKey: BearerRotation.attemptKey) == nil && !rotation.isUnconfirmed)
        #expect(rotation.isDue(now: start.addingTimeInterval(120)))
    }

    @Test func aClockSetBackDoesNotBlockIt() {
        let rotation = BearerRotation(defaults: freshDefaults())
        rotation.noteAttempt(at: start)
        rotation.noteSuccess(at: start)
        #expect(rotation.isDue(now: start.addingTimeInterval(-3600)))
    }
}

@Suite struct LaunchGateTextTests {
    @Test func theBuildFailedScreenDoesNotAssumeALockedPhone() {
        let text = [LaunchGateText.title, LaunchGateText.detail, LaunchGateText.retry].joined(separator: " ")
        #expect(!text.localizedCaseInsensitiveContains("unlock"))
        // The button names itself; the line carries only what to do when retrying keeps failing.
        #expect(LaunchGateText.detail.contains("storage") && !LaunchGateText.detail.contains(LaunchGateText.retry))
    }
}

@Suite @MainActor struct WatchdogTrackingStateTests {
    private func point(at seconds: TimeInterval) -> Point {
        Point(
            timestamp: Date(timeIntervalSince1970: seconds), utcOffsetMinutes: 0, latitude: 1, longitude: 2, altitude: nil,
            horizontalAccuracy: 10, speed: -1, course: -1, source: .phone)
    }

    /// The watchdog's recency: the newest recorded time, whatever order the points arrive in, also after a relaunch.
    @Test func keepsTheNewestRecordedTimeAcrossARelaunch() {
        let defaults = freshDefaults()
        let state = WatchdogTrackingState(defaults: defaults)
        #expect(state.lastRecordedAt == nil)
        state.didRecord(point(at: 2000))
        state.didRecord(point(at: 1000))
        #expect(state.lastRecordedAt == Date(timeIntervalSince1970: 2000))

        let relaunched = WatchdogTrackingState(defaults: defaults)
        #expect(relaunched.lastRecordedAt == Date(timeIntervalSince1970: 2000))
        relaunched.didRecord(point(at: 1500))
        #expect(relaunched.lastRecordedAt == Date(timeIntervalSince1970: 2000))
        relaunched.didRecord(point(at: 3000))
        #expect(relaunched.lastRecordedAt == Date(timeIntervalSince1970: 3000))
    }

    /// What a presence answer carries: the newest fix this process has seen. Recording a point does not set it, and a
    /// relaunch starts without one.
    @Test func keepsTheNewestSeenFixInMemoryOnly() {
        let defaults = freshDefaults()
        let state = WatchdogTrackingState(defaults: defaults)
        state.didRecord(point(at: 5000))
        #expect(state.lastFix == nil)
        state.noteFix(point(at: 2000))
        state.noteFix(point(at: 1000))
        #expect(state.lastFix == point(at: 2000))
        state.noteFix(point(at: 3000))
        #expect(state.lastFix == point(at: 3000))
        #expect(state.lastRecordedAt == Date(timeIntervalSince1970: 5000), "a seen fix is not a recorded one")

        #expect(WatchdogTrackingState(defaults: defaults).lastFix == nil)
    }
}

@Suite @MainActor struct FeatureHostTests {
    @Test func launchesTheFeaturesInOrder() {
        // The exact startup list, in order: a duplicate in place of the Watch receiver keeps the count at four.
        let expected: [any FeatureEntry.Type] = [
            WatchFeature.self, ZonesFeature.self, MapFeature.self, ImportFeature.self
        ]
        #expect(FeatureHost.launched.map { ObjectIdentifier($0) } == expected.map { ObjectIdentifier($0) })
    }
}

@Suite struct SettingsTests {
    @Test func clampsTheThresholdAndBumpsTheVersionOnContextChanges() {
        let store = HeartbeatSettingsStore(defaults: freshDefaults())
        #expect(store.update { $0.staleAfterSeconds = 5 }.staleAfterSeconds == 30)
        #expect(store.update { $0.staleAfterSeconds = 99_999 }.staleAfterSeconds == 3600)
        let before = store.current.configVersion
        #expect(store.update { $0.staleAfterSeconds = 120 }.configVersion == before + 1)
    }

    @Test func persistsAcrossInstances() {
        let d = freshDefaults()
        HeartbeatSettingsStore(defaults: d).update { $0.staleAfterSeconds = 90 }
        let s = HeartbeatSettingsStore(defaults: d).current
        #expect(s.staleAfterSeconds == 90)
    }

    @Test func heartbeatIsAThirdOfTheThresholdWithAFloor() {
        var s = HeartbeatSettings()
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

@Suite struct HistoryWiringTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("trackex-history-\(UUID().uuidString)", isDirectory: true)
    }

    @Test func createsTheProtectedCacheDirectory() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try AppServices.historyCacheDirectory(in: root)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        #expect(directory.path.hasPrefix(root.path))
        #expect(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    /// #162: cached history is unreadable while the device is locked. A platform that keeps no protection class
    /// (the simulator can report none) says nothing, so the class is checked where one is reported, and a file
    /// made in the directory is read for the same class.
    @Test func theCacheDirectoryHasCompleteFileProtection() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try AppServices.historyCacheDirectory(in: root)
        let file = directory.appendingPathComponent("probe.json")
        try Data("{}".utf8).write(to: file)
        for url in [directory, file] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let protection = attributes[.protectionKey] as? FileProtectionType {
                #expect(protection == .complete || protection == .completeUntilFirstUserAuthentication,
                        "\(url.lastPathComponent) is \(protection.rawValue)")
            }
        }
        if let protection = try FileManager.default.attributesOfItem(atPath: directory.path)[.protectionKey] as? FileProtectionType {
            #expect(protection == .complete)
        }
    }

    @Test func leavesDerivedDataOutOfBackups() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = AppServices.backupExcludedDirectory(root.appendingPathComponent("uploads", isDirectory: true))
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        #expect(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    /// A point the hub does not have yet exists only on the phone, so its backup has to hold the database.
    @Test func theHistoryStaysInBackups() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AppServices.openStore(in: root)
        defer { try? store.close() }
        for url in [root, root.appendingPathComponent("trackex.sqlite")] {
            #expect(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true)
        }
    }

    @Test func anUnpairedStoreFailsAsNotPairedWithoutCrashing() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try PhoneStore(path: root.appendingPathComponent("t.sqlite").path)
        let history = HistoryStore(
            hub: ScriptedHub(state: .unpaired), store: store, cacheDirectory: try AppServices.historyCacheDirectory(in: root))
        await #expect(throws: HubError.notPaired) { try await history.days(from: LocalDay("2026-01-01")!, to: LocalDay("2026-01-02")!) }
        #expect(try await history.clipCircles().isEmpty)
    }
}

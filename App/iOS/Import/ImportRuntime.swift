import Foundation
import HealthKit
import TrackexCore
import TrackexHistory
import TrackexHubClient
import TrackexImport
import UIKit

/// Health import state kept in `UserDefaults`: the anchor and the imported route UUIDs. The phone
/// store is not part of `AppEnvironment`, so this folder keeps its own record; a route read again is
/// still dropped as duplicate points by `PointSink` (idempotency key).
struct DefaultsHealthState: HealthImportStateStoring, @unchecked Sendable {
    static let anchorKey = "import.health.anchor"
    static let routesKey = "import.health.routes"
    /// Set when any trigger (launch, background delivery or the button) imports a route: reading works.
    static let workedKey = "import.health.worked"
    let defaults: UserDefaults

    func healthAnchor() async throws -> Data? { defaults.data(forKey: Self.anchorKey) }

    func setHealthAnchor(_ anchor: Data) async throws { defaults.set(anchor, forKey: Self.anchorKey) }

    func isRouteImported(_ uuid: UUID) async throws -> Bool {
        (defaults.stringArray(forKey: Self.routesKey) ?? []).contains(uuid.uuidString)
    }

    func markRouteImported(_ uuid: UUID, source: PointSource) async throws {
        var all = defaults.stringArray(forKey: Self.routesKey) ?? []
        if !all.contains(uuid.uuidString) { all.append(uuid.uuidString) }
        defaults.set(all, forKey: Self.routesKey)
        defaults.set(true, forKey: Self.workedKey)
    }
}

/// Asks for Health read access (workout routes and workouts), once.
struct HealthAccess: @unchecked Sendable {
    static let askedKey = "import.health.asked"
    let store: HKHealthStore
    let defaults: UserDefaults

    var available: Bool { HKHealthStore.isHealthDataAvailable() }
    var asked: Bool { defaults.bool(forKey: Self.askedKey) }

    /// Shows the system sheet at most once; a second call returns without asking.
    func requestOnce() async throws {
        guard available, !asked else { return }
        try await store.requestAuthorization(toShare: [], read: [HKSeriesType.workoutRoute(), HKObjectType.workoutType()])
        defaults.set(true, forKey: Self.askedKey)
    }
}

/// The shared import machinery: one coordinator and one import screen model per process, so a running
/// import survives leaving and re-opening the screen. Imports write through the environment's plain
/// sink (no upload after every commit) and ask for one upload when a file or Health run is done.
@MainActor
final class ImportRuntime {
    private static var instance: ImportRuntime?

    private let source: HealthKitRouteSource
    let coordinator: HealthImportCoordinator
    /// The importer the coordinator runs, for the screen's preview before a manual import.
    let importer: HealthRouteImporter
    /// The store's dry run behind the import previews; nil when the environment's sink has none, and then
    /// the screen imports nothing (every import is previewed first).
    let previewer: (any ImportPreviewing)?
    /// The store's import runs and their undo; nil when the environment's sink has none (no undo then).
    let recorder: (any ImportRecording)?
    /// Whether the owner has confirmed Health importing; launch and background delivery wait for it.
    let confirmation: HealthConfirmation
    /// Imports wait until the zones are settled (DEC-055); Health runs started by launch or background delivery
    /// defer without moving the anchor while it is shut.
    let zoneGate: ZoneImportGate
    /// Imports start only when the paired hub can undo them (#217).
    let undoGate: ImportUndoGate
    /// The zone editor, for the gate's "Add zones".
    let environment: AppEnvironment
    let access: HealthAccess
    let sink: any PointSink
    let defaults: UserDefaults
    /// Starts one outbox flush in the background and returns at once.
    let requestUpload: @Sendable () -> Void
    /// Sample data's switch (item 12G) when the environment has one: while it is on no Health or GPX import runs.
    let sampleData: SampleDataSwitch?
    var sampleOn: Bool { sampleData?.isOn == true }
    /// The one screen model; the screen shows it whenever it is opened.
    private var importModel: ImportModel?
    var model: ImportModel {
        if let importModel { return importModel }
        let model = ImportModel(runtime: self)
        importModel = model
        return model
    }
    private(set) var stopped = false

    /// Runs before wiping defaults, including on a resumed reset where no import runtime was built.
    static func stop() async throws {
        guard let instance else {
            try await HealthKitRouteSource().stopBackgroundDelivery()
            return
        }
        instance.stopped = true
        async let files: Void? = instance.importModel?.stop()
        await instance.coordinator.stop()
        _ = await files
        instance.importModel = nil
        defer { Self.instance = nil }
        try await instance.source.stopBackgroundDelivery()
    }

    static func shared(for environment: AppEnvironment, defaults: UserDefaults = .standard) -> ImportRuntime {
        if let instance { return instance }
        let outbox = environment.outbox
        let requestUpload: @Sendable () -> Void = { Task { await outbox.flush() } }
        let store = HKHealthStore()
        let source = HealthKitRouteSource(store: store)
        let backgroundTime: @Sendable () async -> @Sendable () async -> Void = {
            let time = await BackgroundTime(name: "health-import")
            return { await time.end() }
        }
        let recorder = environment.plainPointSink as? any ImportRecording
        // Each Health run (button, launch or background delivery) is one import run, so it can be undone whole.
        var runSink: (@Sendable () -> any PointSink)?
        if let recorder {
            runSink = { recorder.importSink(.health, title: "Health workouts") }
        }
        let importer = HealthRouteImporter(
            source: source, state: DefaultsHealthState(defaults: defaults), sink: environment.plainPointSink,
            requestUpload: requestUpload, backgroundTime: backgroundTime, runSink: runSink)
        let zoneGate = ZoneRestore.gate(defaults: defaults)
        let undoGate = Self.undoGate(for: environment, defaults: defaults)
        let sampleData = Self.sampleData(in: environment)
        let created = ImportRuntime(
            source: source, coordinator: HealthImportCoordinator(
                source: source, importer: importer, diagnostics: environment.diagnostics,
                // Shut while sample data is on: launch, background delivery and confirmed runs defer without
                // moving the anchor, so nothing reaches the store until it is left.
                zonesSettled: {
                    guard sampleData?.isOn != true else { return false }
                    // A hub without import undo takes no Health run either, until it is updated (#217).
                    guard await undoGate.check() == .allowed else { return false }
                    return await zoneGate.zonesSettled()
                },
                // A Health delivery in a running process is a wake like any other: check Location on it. The
                // delivery reports completion only after the check (at most 5 s), so iOS cannot suspend
                // the app before it finishes.
                wake: { @MainActor in await ShellLauncher.shared.model?.checkLocationAccessNow(trigger: "health_delivery") }),
            importer: importer, previewer: environment.plainPointSink as? any ImportPreviewing, recorder: recorder,
            zoneGate: zoneGate, undoGate: undoGate, environment: environment,
            access: HealthAccess(store: store, defaults: defaults), sink: environment.plainPointSink, defaults: defaults,
            requestUpload: requestUpload, sampleData: sampleData)
        // Before anything reads the confirmation: an install from before previews keeps its delivery.
        created.confirmation.settleUpgrade(
            askedBefore: created.access.asked,
            importedBefore: defaults.data(forKey: DefaultsHealthState.anchorKey) != nil
                || !(defaults.stringArray(forKey: DefaultsHealthState.routesKey) ?? []).isEmpty)
        instance = created
        return created
    }

    /// True once the owner has confirmed Health importing (a confirmed preview's run has started), or the
    /// install had asked for or imported Health before previews existed.
    var healthConfirmed: Bool { confirmation.isConfirmed }

    /// The paired hub's import undo, asked through the app's hub client; a stand-in hub (UI tests) is not asked.
    nonisolated static func undoGate(for environment: AppEnvironment, defaults: UserDefaults) -> ImportUndoGate {
        guard let client = environment.hub as? HubClient else { return .open(defaults: defaults) }
        return ImportUndoGate(
            defaults: defaults,
            pin: {
                guard case let .paired(credential) = await client.pairingState() else { return nil }
                return credential.tlsPin
            },
            probe: { try await client.supportsImportUndo() })
    }

    /// The switch the app's environment carries on its outbox (`AppServices.switched`), if any.
    nonisolated static func sampleData(in environment: AppEnvironment) -> SampleDataSwitch? {
        (environment.outbox as? SampleSwitchedOutbox)?.sampleData
    }

    private init(
        source: HealthKitRouteSource, coordinator: HealthImportCoordinator, importer: HealthRouteImporter,
        previewer: (any ImportPreviewing)?,
        recorder: (any ImportRecording)?, zoneGate: ZoneImportGate, undoGate: ImportUndoGate, environment: AppEnvironment,
        access: HealthAccess,
        sink: any PointSink, defaults: UserDefaults, requestUpload: @escaping @Sendable () -> Void,
        sampleData: SampleDataSwitch?
    ) {
        self.sampleData = sampleData
        self.source = source
        self.zoneGate = zoneGate
        self.undoGate = undoGate
        self.environment = environment
        self.coordinator = coordinator
        self.importer = importer
        self.previewer = previewer
        self.recorder = recorder
        self.access = access
        self.sink = sink
        self.defaults = defaults
        self.requestUpload = requestUpload
        confirmation = HealthConfirmation(defaults: defaults)
    }
}

/// One stretch of background time, so a Health import keeps going for a while after the app leaves
/// the screen; whatever is left is picked up on the next run (imported routes are recorded one by one).
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

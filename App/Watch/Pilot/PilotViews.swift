import SwiftUI
import TrackexCore
import TrackexUI
import TrackexWatchSync

/// The pilot's main screen: state, phone presence and the one control. A long press on the state opens the
/// hidden Diagnostics screen.
struct PilotStatusView: View {
    let controller: PilotController
    @State private var showDiagnostics = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                Text(controller.policy.state.rawValue)
                    .font(TTType.pilotState)
                    .foregroundStyle(stateColour)
                    .onLongPressGesture(minimumDuration: 1) { showDiagnostics = true }
                Text(controller.policy.phoneAbsent ? "Phone absent" : "Phone present")
                    .font(TTType.pilotDetail)
                    .foregroundStyle(controller.policy.phoneAbsent ? Color.statusPending : Color.textTertiary)
                Text("Mechanism \(controller.policy.mode.mechanism)")
                    .font(TTType.pilotDetail)
                PrimaryControl(controller: controller)
            }
            .navigationDestination(isPresented: $showDiagnostics) { DiagnosticsView(controller: controller) }
        }
    }

    private var stateColour: Color {
        switch controller.policy.state {
        case .full, .zoneSleep: .statusOK
        case .needsReArm: .statusError
        case .dormant: .trackexAccent
        case .idle, .stopped: .textTertiary
        }
    }
}

/// Arm or start, re-arm, or stop, as the mechanism and state allow.
struct PrimaryControl: View {
    let controller: PilotController

    var body: some View {
        let policy = controller.policy
        if policy.isTracking || policy.state == .dormant {
            Button("Stop") { controller.stopPressed() }
        } else if policy.state == .needsReArm {
            Button("Re-arm") { controller.reArmTapped(via: "app") }
                .tint(.statusError)
        } else {
            Button(policy.mode == .a ? "Arm" : "Start") { controller.onePress(.app) }
                .tint(.trackexAccent)
        }
    }
}

/// The hidden Diagnostics screen: build and commit, mechanism switch, phone heartbeat, queue, test zone,
/// protocol phase and log export.
struct DiagnosticsView: View {
    let controller: PilotController
    @State private var phase = 1

    var body: some View {
        List {
            Section("Build") {
                Text("Build \(controller.identity.buildNumber)")
                Text("Commit \(controller.identity.commit)").font(TTType.pilotDetail)
            }
            Section("Mechanism") {
                Picker("Mode", selection: Binding(get: { controller.policy.mode }, set: { controller.setMode($0) })) {
                    Text("A zero touch").tag(WatchMode.a)
                    Text("B one press").tag(WatchMode.b)
                }
                Text("State \(controller.policy.state.rawValue)")
                PrimaryControl(controller: controller)
            }
            PhoneSection(controller: controller)
            QueueSection(controller: controller)
            TestZoneSection(controller: controller)
            Section("Phase") {
                Stepper("Phase \(phase)", value: $phase, in: 1...8)
                Button("Start phase \(phase)") { controller.startPhase(phase) }
            }
            ExportSection(controller: controller)
        }
        .navigationTitle("Diagnostics")
        .onAppear { phase = controller.snapshot.phase }
    }
}

private struct PhoneSection: View {
    let controller: PilotController

    var body: some View {
        Section("Phone") {
            Text(controller.policy.phoneAbsent ? "Absent" : "Present")
                .foregroundStyle(controller.policy.phoneAbsent ? Color.statusPending : Color.statusOK)
            if let heartbeat = controller.policy.lastHeartbeat {
                Text("Heartbeat \(heartbeat, style: .relative) ago")
            } else {
                Text("No heartbeat yet")
            }
            Text("Stale after \(Int(controller.policy.staleAfter)) s")
        }
    }
}

private struct QueueSection: View {
    let controller: PilotController

    var body: some View {
        Section("Points") {
            Text("Pending \(controller.pendingPoints)")
            Text("Unacknowledged \(controller.unacknowledgedSeqs.count)")
            if let fix = controller.lastFix {
                Text("Last fix \(Int(fix.horizontalAccuracy)) m, \(fix.source)")
            }
            Button("Send now") { Task { await controller.flush(reason: "diagnostics") } }
        }
    }
}

private struct TestZoneSection: View {
    let controller: PilotController
    @State private var working = false

    var body: some View {
        Section("Test zone") {
            if let zone = controller.snapshot.testZone {
                Text("Set, \(Int(zone.radiusMetres)) m")
                Button("Clear test zone") { controller.clearTestZone() }
            } else {
                Text("None")
            }
            Stepper(
                "Radius \(Int(controller.snapshot.testZoneRadius)) m",
                value: Binding(get: { controller.snapshot.testZoneRadius }, set: { controller.snapshot.testZoneRadius = $0 }),
                in: 50...1000, step: 50)
            Button(working ? "Locating" : "Set test zone here") {
                working = true
                Task {
                    await controller.setTestZoneHere()
                    working = false
                }
            }
            .disabled(working)
        }
    }
}

private struct ExportSection: View {
    let controller: PilotController

    var body: some View {
        Section("Logs") {
            Button("Prepare export") { controller.prepareExport() }
            if let url = controller.exportURL {
                ShareLink(item: url) { Text("Share logs") }
            }
        }
    }
}

extension PilotController {
    func prepareExport() {
        do {
            exportURL = try log.exportFile()
        } catch {
            record(.alert, ["type": .string("export_failed"), "error": .string("\(error)")])
        }
    }
}

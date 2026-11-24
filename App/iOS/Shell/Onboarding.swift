import SwiftUI
import TrackexCore
import TrackexUI

/// The first-run steps, in the order they are shown.
enum OnboardingStep: Int, CaseIterable, Sendable {
    case location, notifications, pairing, importHistory

    /// The first step still to do: permissions not asked yet, pairing while unpaired, and always the
    /// `ImportFeature` step at the end.
    static func first(facts: PermissionFacts, paired: Bool) -> OnboardingStep {
        allCases.first { !$0.isDone(facts: facts, paired: paired) } ?? .importHistory
    }

    /// The step after this one that is still to do.
    func next(facts: PermissionFacts, paired: Bool) -> OnboardingStep {
        Self.allCases.first { $0.rawValue > rawValue && !$0.isDone(facts: facts, paired: paired) } ?? .importHistory
    }

    func isDone(facts: PermissionFacts, paired: Bool) -> Bool {
        switch self {
        case .location: facts.location != .notAsked
        case .notifications: facts.notifications != .notAsked
        case .pairing: paired
        case .importHistory: false
        }
    }
}

/// The large step glyph in a soft accent tile.
struct OnboardingGlyph: View {
    let symbol: String

    private static let tile: CGFloat = 96
    private static let tileRadius: CGFloat = 28

    var body: some View {
        Image(systemName: symbol)
            .font(TTType.heroSymbol)
            .imageScale(.large)
            .foregroundStyle(Color.trackexAccent)
            .frame(width: Self.tile, height: Self.tile)
            .background(
                Color.trackexAccent.opacity(TTOpacity.tint),
                in: RoundedRectangle(cornerRadius: Self.tileRadius, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}

/// The page dots at the bottom of each onboarding step.
struct OnboardingDots: View {
    let step: OnboardingStep

    private static let dot: CGFloat = 7

    var body: some View {
        HStack(spacing: TTSpace.s) {
            ForEach(OnboardingStep.allCases, id: \.self) { item in
                Circle()
                    .fill(item == step ? Color.trackexAccent : Color.surfaceControl)
                    .frame(width: Self.dot, height: Self.dot)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(step.rawValue + 1) of \(OnboardingStep.allCases.count)")
    }
}

/// The line under the Location explanation when the answer was not Always with Precise Location, named
/// by cause as the map's stop banner names it.
enum LocationNote {
    static func text(for setting: LocationSetting) -> String? {
        // Not answered yet is not a cause here: onboarding is about to ask.
        guard let cause = MapStopCause(setting), cause != .notSetUp else { return nil }
        let fix: String = switch cause {
        case .whileUsing: "Choose Always in Settings"
        case .locationOff: "Turn Location on in Settings and choose Always"
        case .preciseOff: "Turn Precise Location on in Settings"
        case .notSetUp, .paused: ""
        }
        return "\(cause.message). \(fix), or continue and trackex will remind you."
    }
}

/// One explanation screen before each prompt. The text scrolls at large text sizes; the buttons and
/// the page dots stay at the bottom.
private struct ExplanationPage: View {
    let step: OnboardingStep
    let symbol: String
    let title: String
    let text: String
    let action: String
    var note: String?
    var secondary: (title: String, perform: () -> Void)?
    let perform: () async -> Void
    @State private var busy = false

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: TTSpace.l) {
                    Spacer(minLength: 0)
                    OnboardingGlyph(symbol: symbol)
                        .padding(.bottom, TTSpace.m)
                    Text(title)
                        .font(TTType.pageTitle)
                        .foregroundStyle(Color.textPrimary)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    Text(text)
                        .font(TTType.bodyText)
                        .foregroundStyle(Color.textSecondary)
                        .multilineTextAlignment(.center)
                    if let note {
                        Text(note)
                            .font(TTType.footnote)
                            .foregroundStyle(Color.statusPending)
                            .multilineTextAlignment(.center)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, TTSpace.screenPadding * 2)
                .padding(.vertical, TTSpace.l)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .safeAreaInset(edge: .bottom) { actions }
        .background(Color.surfaceBase)
    }

    private var actions: some View {
        VStack(spacing: TTSpace.m) {
            Button {
                busy = true
                Task {
                    await perform()
                    busy = false
                }
            } label: {
                Text(action)
            }
            .buttonStyle(CapsuleButtonStyle())
            .disabled(busy)
            if let secondary {
                Button(secondary.title, action: secondary.perform)
                    .buttonStyle(CapsuleButtonStyle(kind: .control, height: TTLayout.minimumTapTarget))
            }
            OnboardingDots(step: step)
        }
        .padding(.horizontal, TTSpace.screenPadding * 2)
        .padding(.top, TTSpace.s)
        .padding(.bottom, TTSpace.l)
        .background(Color.surfaceBase)
    }
}

/// The first-run flow: Location (Always), notifications, pairing, then the places to leave out and the
/// `ImportFeature` onboarding step; each permission is asked after its own explanation screen.
struct OnboardingView: View {
    let model: AppModel
    @State private var step: OnboardingStep?
    @State private var locationNote: String?
    @State private var showZones = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch step {
            case nil: ProgressView().tint(Color.trackexAccent)
            case .location?: locationPage
            case .notifications?:
                ExplanationPage(
                    step: .notifications, symbol: "bell.badge.fill", title: "Notifications",
                    text: "trackex sends one alert when tracking has stopped while you are moving, so no day is lost. "
                        + "It sends nothing else.",
                    action: "Continue") {
                        _ = await model.permissions.requestNotifications()
                        await model.refreshNotificationAnswer()
                        await advance()
                    }
            case .pairing?:
                PairingView(model: model, notNow: { Task { await advance() } }, paired: { await advance() })
                    .safeAreaInset(edge: .bottom) {
                        OnboardingDots(step: .pairing)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, TTSpace.s)
                            .background(Color.surfaceBase)
                    }
            case .importHistory?:
                importPage
            }
        }
        .task { await start() }
        .onChange(of: scenePhase) { _, phase in
            // Back from iOS Settings: go on by itself once Location is Always and precise.
            guard phase == .active, step == .location, locationNote != nil else { return }
            Task { await recheckLocation() }
        }
    }

    private var locationPage: some View {
        ExplanationPage(
            step: .location, symbol: "location.fill", title: "Location, Always",
            text: "trackex records where you go in the background, all day. Choose Always and keep Precise Location on; "
                + "nothing is recorded inside your excluded zones.",
            action: locationNote == nil ? "Continue" : "Continue anyway", note: locationNote,
            secondary: settingsAction) {
                if locationNote != nil {
                    await advance()
                    return
                }
                _ = await model.permissions.requestLocation()
                model.startTrackingIfAllowed()
                await recheckLocation()
            }
    }

    private var settingsAction: (title: String, perform: () -> Void)? {
        guard locationNote != nil else { return nil }
        return (title: "Open Settings", perform: { PermissionRequester.openSystemSettings() })
    }

    /// Goes on when Location is Always and precise; otherwise names what is missing.
    private func recheckLocation() async {
        let setting = PermissionRequester.currentLocationSetting()
        if let note = LocationNote.text(for: setting) {
            locationNote = note
        } else if setting.authorisation == .notDetermined {
            locationNote = nil
        } else {
            locationNote = nil
            model.startTrackingIfAllowed()
            await advance()
        }
    }

    /// Places to leave out come first, so home and work are never recorded or imported.
    private var placesCard: some View {
        VStack(alignment: .leading, spacing: TTSpace.m) {
            Text("Before you import, choose places to leave out, such as home and work. Nothing inside them is "
                + "recorded or shown.")
                .font(TTType.bodyText)
                .foregroundStyle(Color.textSecondary)
            Button("Choose places to leave out") { showZones = true }
                .buttonStyle(CapsuleButtonStyle(kind: .control, height: TTLayout.minimumTapTarget))
                .accessibilityIdentifier("onboarding.places")
        }
        .padding(TTSpace.cardPadding)
        .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
        .padding(.horizontal, TTSpace.screenPadding)
        .padding(.top, TTSpace.m)
    }

    private var importPage: some View {
        VStack(spacing: 0) {
            if model.zonesSettled {
                placesCard
            } else {
                // A fresh install waiting for its zones (DEC-062): nothing is recorded or imported until then.
                ZoneRestoreCard(
                    zones: model.environment.zones, addZones: { showZones = true },
                    choose: { model.chooseWithoutZones(startWithoutZones: $0) }, doneAdding: { model.doneAddingZones() })
                    .padding(.horizontal, TTSpace.screenPadding)
                    .padding(.top, TTSpace.m)
            }
            FeatureHost.entry(ImportFeature.self, model.environment)
            VStack(spacing: TTSpace.l) {
                Button {
                    model.finishOnboarding()
                    // "Continue anyway" promised a reminder: the check is skipped until onboarding is
                    // finished, so run it now instead of waiting for the next foreground.
                    model.checkLocationAccess()
                } label: {
                    Text("Finish")
                }
                // A Health import keeps running after onboarding ends; the Import screen shows its progress.
                .buttonStyle(CapsuleButtonStyle())
                OnboardingDots(step: .importHistory)
            }
            .padding(.horizontal, TTSpace.screenPadding)
            .padding(.vertical, TTSpace.l)
        }
        .background(Color.surfaceBase)
        .navigationDestination(isPresented: $showZones) { FeatureHost.entry(ZonesFeature.self, model.environment) }
    }

    private func start() async {
        let facts = await model.permissions.facts()
        step = OnboardingStep.first(facts: facts, paired: await model.isPaired())
    }

    private func advance() async {
        let facts = await model.permissions.facts()
        let paired = await model.isPaired()
        step = (step ?? .location).next(facts: facts, paired: paired)
    }
}

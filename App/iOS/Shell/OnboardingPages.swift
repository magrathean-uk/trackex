import SwiftUI
import TrackexCore
import TrackexUI

// Pages 1 to 3 of first run (docs/design/DESIGN.md, "First run"; docs/design/mockups/onboarding.html). The
// type names and initialisers are fixed by B6.0: OnboardingView calls them. The words are in OnboardingCopy.

/// Page 1. "Get started" is the primary action; "Try with sample data" the secondary, which runs `onTrySample`
/// (the shell's route into sample mode, `OnboardingView.onTrySample`). A refusal (false: the phone is paired or
/// already holds data) leaves Welcome showing why.
struct WelcomePage: View {
    let model: AppModel
    let onContinue: @MainActor () async -> Void
    let onTrySample: @MainActor () async -> Bool
    @State private var sampleRefused = false
    @State private var tryingSample = false

    init(model: AppModel, onContinue: @escaping @MainActor () async -> Void,
         onTrySample: @escaping @MainActor () async -> Bool = { false }) {
        self.model = model
        self.onContinue = onContinue
        self.onTrySample = onTrySample
    }

    var body: some View {
        OnboardingPage(
            title: OnboardingCopy.Welcome.title, message: OnboardingCopy.Welcome.message,
            primary: OnboardingAction(OnboardingCopy.Welcome.primary, perform: onContinue),
            secondary: OnboardingAction(
                OnboardingCopy.Welcome.trySample, identifier: "onboarding.sample", perform: trySample),
            hero: { WelcomeArt() },
            content: {
                OnboardingFactGroup {
                    ForEach(OnboardingCopy.Welcome.facts) { fact in
                        OnboardingFactRow(symbol: fact.symbol, title: fact.title, detail: fact.detail)
                    }
                }
                if sampleRefused {
                    OnboardingNoteCard(text: OnboardingCopy.Welcome.sampleRefused)
                        .accessibilityIdentifier("onboarding.sampleRefused")
                }
            })
    }

    /// A second tap while the first is still asking is ignored, so it never shows a refusal of its own.
    private func trySample() async {
        guard !tryingSample else { return }
        tryingSample = true
        defer { tryingSample = false }
        sampleRefused = !(await onTrySample())
    }
}

/// Page 2: Location, While Using then Always, with Precise Location. "Continue anyway" is always the secondary
/// action, so the owner is never forced to grant Always (guideline 5.1.1). Motion is never asked.
struct TrackingPage: View {
    let model: AppModel
    let onContinue: @MainActor () async -> Void
    /// What is missing after the answer (see `LocationNote`); nil until Location has been answered short of
    /// Always with Precise Location.
    @State private var blockedMessage: String?
    @Environment(\.scenePhase) private var scenePhase

    init(model: AppModel, onContinue: @escaping @MainActor () async -> Void) {
        self.model = model
        self.onContinue = onContinue
    }

    var body: some View {
        OnboardingPage(
            symbol: blockedMessage == nil ? "location.fill" : "location",
            title: blockedMessage == nil ? OnboardingCopy.Tracking.title : OnboardingCopy.Tracking.blockedTitle,
            message: blockedMessage ?? OnboardingCopy.Tracking.message,
            primary: primary,
            secondary: OnboardingAction(OnboardingCopy.Tracking.secondary, perform: onContinue)) {
                if blockedMessage == nil {
                    OnboardingFactGroup {
                    ForEach(OnboardingCopy.Tracking.facts) { fact in
                        OnboardingFactRow(symbol: fact.symbol, title: fact.title, detail: fact.detail)
                    }
                }
                } else {
                    OnboardingNoteCard(text: OnboardingCopy.Tracking.blockedNote)
                }
            }
            .onChange(of: scenePhase) { _, phase in
                // Back from iOS Settings: go on by itself once Location is Always and precise.
                guard phase == .active, blockedMessage != nil else { return }
                Task { await recheckLocation() }
            }
    }

    private var primary: OnboardingAction {
        if blockedMessage != nil {
            return OnboardingAction(OnboardingCopy.Tracking.openSettings) { PermissionRequester.openSystemSettings() }
        }
        return OnboardingAction(OnboardingCopy.Tracking.primary) {
            _ = await model.permissions.requestLocation()
            model.startTrackingIfAllowed()
            await recheckLocation()
        }
    }

    /// Reads the live setting (the accuracy too, so a Precise Location switched off in Settings is seen), then
    /// goes on when Location is Always and precise, or names what is missing. Nothing is read before an await
    /// and used after it.
    private func recheckLocation() async {
        switch LocationRecheck.outcome(for: PermissionRequester.currentLocationSetting()) {
        case let .blocked(message):
            blockedMessage = message
        case .ask:
            blockedMessage = nil
        case .proceed:
            blockedMessage = nil
            model.startTrackingIfAllowed()
            await onContinue()
        }
    }
}

/// Page 3.
struct PrivacyPage: View {
    let onContinue: @MainActor () async -> Void

    init(onContinue: @escaping @MainActor () async -> Void) {
        self.onContinue = onContinue
    }

    var body: some View {
        OnboardingPage(
            symbol: "lock", title: OnboardingCopy.Privacy.title, message: OnboardingCopy.Privacy.message,
            primary: OnboardingAction(OnboardingCopy.Privacy.primary, perform: onContinue)) {
                OnboardingFactGroup {
                    ForEach(OnboardingCopy.Privacy.facts) { fact in
                        OnboardingFactRow(symbol: fact.symbol, title: fact.title, detail: fact.detail)
                    }
                }
            }
    }
}

// MARK: Location answer

/// What the Tracking page does with the live Location setting after the system prompts or a return from
/// Settings. Pure, so it is tested without CoreLocation.
enum LocationRecheck: Equatable {
    /// Not answered yet: stay and ask.
    case ask
    /// Always with Precise Location: go on.
    case proceed
    /// Answered short of that: the message names the missing permission.
    case blocked(String)

    static func outcome(for setting: LocationSetting) -> LocationRecheck {
        if let note = LocationNote.text(for: setting) { return .blocked(note) }
        return setting.authorisation == .notDetermined ? .ask : .proceed
    }
}

/// The line under "Allow background tracking" when the answer was not Always with Precise Location, named
/// by cause as the map's stop banner names it.
enum LocationNote {
    static func text(for setting: LocationSetting) -> String? {
        // Not answered yet is not a cause here: onboarding is about to ask.
        guard let cause = MapStopCause(setting), cause != .notSetUp else { return nil }
        let fix: String = switch cause {
        case .whileUsing: "In Settings, choose Always and turn on Precise Location"
        case .locationOff: "In Settings, turn Location on, choose Always and turn on Precise Location"
        case .preciseOff: "In Settings, turn Precise Location on"
        case .notSetUp, .paused: ""
        }
        return "\(cause.message). \(fix)."
    }
}

// MARK: Pieces

/// A plain raised card with one line of text (the Tracking page's reassurance after a partial answer).
private struct OnboardingNoteCard: View {
    let text: String

    var body: some View {
        Text(text)
            .font(TTType.label)
            .foregroundStyle(Color.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(TTSpace.m)
            .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
    }
}

/// The Welcome hero: the Trackex mark over invented cartography. The streets, river, district names and the
/// route drawn on it are made up and sit in unit coordinates, so nothing here is a real place or a real trace.
private struct WelcomeArt: View {
    @ScaledMetric(relativeTo: .largeTitle) private var height: CGFloat = 200
    @ScaledMetric(relativeTo: .largeTitle) private var mark: CGFloat = 72

    /// The icon's own corner, as a fraction of its side.
    private static let markCorner: CGFloat = 0.22

    var body: some View {
        FictionalCartography()
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .overlay(alignment: .topTrailing) {
                districtName("Old Town").padding(.top, TTSpace.xl * 2).padding(.trailing, TTSpace.xl * 2)
            }
            .overlay(alignment: .bottomTrailing) { districtName("The Docks").padding(TTSpace.m) }
            .overlay(alignment: .bottomLeading) {
                Image("TrackexBrand")
                    .resizable()
                    .frame(width: mark, height: mark)
                    .clipShape(RoundedRectangle(cornerRadius: mark * Self.markCorner, style: .continuous))
                    .padding(TTSpace.l)
            }
            .clipShape(RoundedRectangle(cornerRadius: TTRadius.floating, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: TTRadius.floating, style: .continuous)
                    .strokeBorder(Color.hairline, lineWidth: 0.5)
            }
            .accessibilityHidden(true)
    }

    private func districtName(_ name: String) -> some View {
        Text(name.uppercased())
            .font(TTType.stripLabel)
            .tracking(1)
            .foregroundStyle(Color.textTertiary)
    }
}

/// Wobbled street grid, a river and a route in three speed bands, on the map backdrop.
private struct FictionalCartography: View {
    private struct Leg {
        let points: [CGPoint]
        let colour: Color
    }

    /// One continuous route in unit coordinates: a walk, a cycle stretch and a drive.
    nonisolated private static func legs() -> [Leg] {
        [
            Leg(points: [CGPoint(x: 0.18, y: 0.0), CGPoint(x: 0.22, y: 0.2), CGPoint(x: 0.34, y: 0.26),
                         CGPoint(x: 0.36, y: 0.5)], colour: Color.speedRamp0),
            Leg(points: [CGPoint(x: 0.36, y: 0.5), CGPoint(x: 0.5, y: 0.54), CGPoint(x: 0.52, y: 0.78)],
                colour: Color.speedRamp2),
            Leg(points: [CGPoint(x: 0.52, y: 0.78), CGPoint(x: 0.7, y: 0.74), CGPoint(x: 0.78, y: 0.3),
                         CGPoint(x: 1.0, y: 0.22)], colour: Color.speedRamp3)
        ]
    }

    var body: some View {
        Canvas { context, size in
            let width = size.width
            let height = size.height
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color.mapBackdrop))
            context.stroke(Self.streets(width: width, height: height), with: .color(Color.surfaceControl), lineWidth: 1.5)
            context.stroke(
                Self.river(width: width, height: height), with: .color(Color.surfaceRaised),
                style: StrokeStyle(lineWidth: 16, lineCap: .round))
            for leg in Self.legs() {
                var path = Path()
                path.addLines(leg.points.map { CGPoint(x: $0.x * width, y: $0.y * height) })
                let round = StrokeStyle(lineWidth: 8, lineCap: .round, lineJoin: .round)
                context.stroke(path, with: .color(leg.colour.opacity(TTOpacity.reference)), style: round)
                context.stroke(
                    path, with: .color(leg.colour),
                    style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            }
        }
    }

    nonisolated private static func wobble(_ column: Int, _ row: Int) -> CGFloat {
        CGFloat(sin(Double(column * 7 + row * 13))) * 6
    }

    nonisolated private static func streets(width: CGFloat, height: CGFloat) -> Path {
        var path = Path()
        let columns = 8
        let rows = 6
        for column in 0...columns {
            let x = width * CGFloat(column) / CGFloat(columns)
            path.move(to: CGPoint(x: x + Self.wobble(column, 0), y: 0))
            for row in 1...rows {
                path.addLine(to: CGPoint(x: x + Self.wobble(column, row), y: height * CGFloat(row) / CGFloat(rows)))
            }
        }
        for row in 0...rows {
            let y = height * CGFloat(row) / CGFloat(rows)
            path.move(to: CGPoint(x: 0, y: y + Self.wobble(row, 20)))
            for column in 1...columns {
                let x = width * CGFloat(column) / CGFloat(columns)
                path.addLine(to: CGPoint(x: x, y: y + Self.wobble(row, column + 20)))
            }
        }
        return path
    }

    nonisolated private static func river(width: CGFloat, height: CGFloat) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 0, y: height * 0.62))
        path.addCurve(
            to: CGPoint(x: width, y: height * 0.45),
            control1: CGPoint(x: width * 0.35, y: height * 0.92),
            control2: CGPoint(x: width * 0.65, y: height * 0.18))
        return path
    }
}

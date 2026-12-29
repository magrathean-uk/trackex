import Foundation
import Testing
import TrackexWatchSync

/// The complication's own state-to-words and glyph mapping (`ComplicationState`, which runs without
/// `TrackexWatchSync`), checked against the Watch screen's so the two cannot drift apart.
@Suite struct ComplicationStateTests {
    private static let states: [(raw: String, state: WatchState)] = [
        ("idle", .idle), ("dormant", .dormant), ("full", .full), ("zone-sleep", .zoneSleep),
        ("needs-re-arm", .needsReArm), ("stopped", .stopped)
    ]

    @Test func everyMirroredStateHasTheScreensGlyphAndTheExpectedWords() {
        let words = ["idle": "Tracking off", "dormant": "Armed", "full": "Tracking", "zone-sleep": "In a zone",
                     "needs-re-arm": "Re-arm", "stopped": "Stopped"]
        for (raw, state) in Self.states {
            let face = ComplicationState(state: raw)
            #expect(face.glyph == WatchStatus(state: state).glyph, "\(raw)")
            #expect(face.text == words[raw], "\(raw)")
        }
    }

    @Test func aMissingOrUnknownStateIsUnavailableNotIdle() {
        for raw in [nil, "", "tracking"] {
            let face = ComplicationState.read(state: raw, currentBoot: 1_781_000_000)
            #expect(face.isUnavailable)
            #expect(face.text == "Status unknown" && face.glyph == "questionmark.circle" && face.cornerText == "Unknown")
            #expect(face.hint == "Open Trackex to check")
        }
    }

    /// Every blocked cause the watch can mirror. The switch is exhaustive, so a new cause cannot compile
    /// without being placed in this walk.
    private static let causes = Array(
        sequence(first: WatchStatus.Blocked.locationOff) { (cause: WatchStatus.Blocked) -> WatchStatus.Blocked? in
            switch cause {
            case .locationOff: .undecided
            case .undecided: .whileUsing
            case .whileUsing: .preciseOff
            case .preciseOff: nil
            }
        })

    private static func faceWords(_ cause: WatchStatus.Blocked) -> (corner: String, hint: String) {
        switch cause {
        case .locationOff: ("Location off", "Allow location in Settings")
        case .undecided: ("Not set", "Allow location to record")
        case .whileUsing: ("Limited", "Choose Always")
        case .preciseOff: ("Precise off", "Turn on Precise Location")
        }
    }

    @Test func everyMirroredCauseReplacesTheFaceOnlyWhileArmed() {
        for cause in Self.causes {
            let words = Self.faceWords(cause)
            for raw in ["dormant", "full", "zone-sleep"] {
                let face = ComplicationState.read(state: raw, blocked: cause.mirrored, currentBoot: 1_781_000_000)
                #expect(face.text == cause.label && face.glyph == "location.slash", "\(raw) \(cause)")
                #expect(face.cornerText == words.corner && face.hint == words.hint, "\(raw) \(cause)")
            }
            for raw in ["idle", "stopped", "needs-re-arm"] {
                let face = ComplicationState.read(state: raw, blocked: cause.mirrored, currentBoot: 1_781_000_000)
                #expect(face.activeBlock == nil, "\(raw) \(cause)")
                #expect(face.text == ComplicationState(state: raw).text, "\(raw) \(cause)")
            }
        }
    }

    @Test func aBlockedCauseAloneReloadsTheTimelineWhenItChangesOrClears() {
        func reading(_ blocked: String?, waiting: Int = 0) -> ComplicationReload.Reading {
            .init(state: "dormant", blocked: blocked, waiting: waiting)
        }
        let values: [String?] = [nil] + Self.causes.map(\.mirrored)
        for old in values {
            for new in values {
                #expect(
                    ComplicationReload.needed(old: reading(old), new: reading(new)) == (old != new),
                    "\(old ?? "none") to \(new ?? "none")")
            }
            #expect(!ComplicationReload.needed(old: reading(old, waiting: 1), new: reading(old, waiting: 2)))
        }
    }

    @Test func waitingPointsShowAHintButNeverTheCount() {
        #expect(ComplicationState(state: "full", waiting: 40).hint == "Points waiting")
        #expect(ComplicationState(state: "full", waiting: 0).hint == nil)
        #expect(ComplicationState(state: "needs-re-arm", waiting: 9).hint == "Tap to restore tracking")
        #expect(ComplicationState(state: "full", waiting: 40).cornerText == "Tracking")
    }

    @Test func aRestartSinceTheMirrorTurnsAnArmedStateIntoReArm() {
        let boot = 1_781_000_000.0
        let face = ComplicationState.read(state: "full", waiting: 3, storedBoot: boot, currentBoot: boot + 40_000)
        #expect(face.state == "needs-re-arm" && face.text == "Re-arm" && face.hint == "Tap to restore tracking")
    }
}

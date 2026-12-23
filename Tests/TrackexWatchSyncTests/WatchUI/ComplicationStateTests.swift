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

    @Test func aBlockedCauseReplacesTheWordGlyphAndHintOnlyWhileArmed() {
        let causes = [("location-off", "Location off", "Allow location in Settings"),
                      ("location-undecided", "Location not set", "Allow location to record"),
                      ("while-using", "Location limited", "Choose Always"),
                      ("precise-off", "Precise off", "Turn on Precise Location")]
        for (cause, text, hint) in causes {
            for raw in ["dormant", "full", "zone-sleep"] {
                let face = ComplicationState(state: raw, blocked: cause)
                #expect(face.text == text && face.hint == hint && face.glyph == "location.slash", "\(raw) \(cause)")
            }
            for raw in ["idle", "stopped", "needs-re-arm"] {
                #expect(ComplicationState(state: raw, blocked: cause).activeBlock == nil, "\(raw) \(cause)")
            }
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

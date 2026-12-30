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
}

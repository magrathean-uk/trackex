import Foundation
import Testing
import TrackexStore
@testable import Trackex

/// #184: what a refused merge says, on a fresh install and on a phone that already records.
@Suite @MainActor struct ZoneLimitCopyTests {
    @Test func theRefusalDetailSaysWhatAppliesAndTheWayOut() {
        // swiftlint:disable:next large_tuple
        let cases: [(name: String, excess: Int, fixableHere: Bool, settled: Bool, says: [String], omits: [String])] = [
            ("already records", 1, true, true,
             ["Only the zones on this phone apply", "not backed up", "delete 1 zone from this phone"], ["If you start now"]),
            ("fresh install", 1, true, false, ["If you start now"], []),
            ("three too many", 3, true, true, ["delete 3 zones from this phone"], []),
            ("backup too large by itself", 2, false, false,
             ["Deleting zones here is not enough", "another phone"], ["To restore the backup"])
        ]
        for (name, excess, fixableHere, settled, says, omits) in cases {
            let detail = ZoneRestoreText.refusalDetail(.init(excess: excess, fixableHere: fixableHere), settled: settled)
            for words in says { #expect(detail.contains(words), "\(name): \(words)") }
            for words in omits { #expect(!detail.contains(words), "\(name): \(words)") }
        }
    }

    @Test func theCardShowsTheWayOutOfARefusedMerge() {
        let refusal = ZoneBackup.Refusal(excess: 2, fixableHere: true)
        let words = ZoneRestoreText.card(backup: .overLimit, zoneCount: 2, refusal: refusal)
        #expect(words.detail == ZoneRestoreText.refusalDetail(refusal, settled: false))
    }

    @Test func theCardKeepsTheRefusalWhileTheBackupCannotBeRead() {
        let refusal = ZoneBackup.Refusal(excess: 2, fixableHere: true)
        for backup in [.notSaved(reason: "test"), .unreadable] as [ZoneBackup.Backup] {
            for count in [0, 2] {
                let words = ZoneRestoreText.card(backup: backup, zoneCount: count, refusal: refusal)
                #expect(words.title == ZoneRestoreText.placesTitle)
                #expect(words.detail == ZoneRestoreText.refusalDetail(refusal, settled: false))
            }
        }
        // A later successful merge clears the refusal, and the card goes on as usual.
        let merged = ZoneRestoreText.card(backup: .saved, zoneCount: 2, refusal: nil)
        #expect(merged.detail == ZoneRestoreText.addingDetail)
    }
}

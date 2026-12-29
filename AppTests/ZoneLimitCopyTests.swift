import Foundation
import Testing
import TrackexStore
@testable import Trackex

/// #184: what a refused merge says, on a fresh install and on a phone that already records.
@Suite @MainActor struct ZoneLimitCopyTests {
    @Test func aPhoneThatAlreadyRecordsIsNotToldThatItHasYetToStart() {
        let refusal = ZoneBackup.Refusal(excess: 1, fixableHere: true)
        let settled = ZoneRestoreText.refusalDetail(refusal, settled: true)
        let fresh = ZoneRestoreText.refusalDetail(refusal, settled: false)
        #expect(settled.contains("Only the zones on this phone apply"))
        #expect(settled.contains("not backed up"))
        #expect(!settled.contains("If you start now"))
        #expect(fresh.contains("If you start now"))
    }

    @Test func theWayOutNamesHowManyZonesToDelete() {
        let one = ZoneRestoreText.refusalDetail(.init(excess: 1, fixableHere: true), settled: true)
        let three = ZoneRestoreText.refusalDetail(.init(excess: 3, fixableHere: true), settled: true)
        #expect(one.contains("delete 1 zone from this phone"))
        #expect(three.contains("delete 3 zones from this phone"))
    }

    @Test func aBackupThatIsTooLargeByItselfIsNotSaidToBeFixableHere() {
        let detail = ZoneRestoreText.refusalDetail(.init(excess: 2, fixableHere: false), settled: false)
        #expect(detail.contains("Deleting zones here is not enough"))
        #expect(detail.contains("another phone"))
        #expect(!detail.contains("To restore the backup"))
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

#if canImport(Darwin)
import Darwin
import Foundation
import Testing
@testable import TrackexStore

/// The history stays in iPhone backups on purpose: a point the hub does not have yet exists nowhere else, so a
/// store left out of backups would lose it with the phone. `docs/architecture/data-and-retention.md` tells the
/// user what a backup holds, so a change here changes that page too.
@Suite struct DeviceBackupTests {
    /// The attribute behind `isExcludedFromBackup`, read directly: the resource value can also be true because of
    /// where the test's temporary folder is.
    private func isMarkedExcluded(_ url: URL) throws -> Bool {
        let size = listxattr(url.path, nil, 0, 0)
        guard size >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard size > 0 else { return false }
        var bytes = [UInt8](repeating: 0, count: size)
        let read = bytes.withUnsafeMutableBytes { buffer in
            listxattr(url.path, buffer.baseAddress?.assumingMemoryBound(to: CChar.self), size, 0)
        }
        guard read >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return String(bytes: bytes.prefix(read), encoding: .utf8)?.lowercased().contains("backup") == true
    }

    @Test func openingTheStoreLeavesItInDeviceBackups() throws {
        let database = try TempDatabase()
        let store = try database.open()
        #expect(try !isMarkedExcluded(database.directory))
        #expect(try !isMarkedExcluded(URL(fileURLWithPath: database.path)))
        try store.close()

        // The same reading sees the mark once it is set, so the two checks above can fail.
        var folder = database.directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        #expect(try isMarkedExcluded(folder))
    }
}
#endif

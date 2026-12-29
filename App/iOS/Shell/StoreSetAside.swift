import Foundation

/// Starting again beside a history file that is damaged. Only ever on the owner's word: the file may be the only place
/// that holds some of the points.
///
/// The move takes several renames and the process can end between any two. Where the files go is therefore saved first,
/// and `resume` finishes the move before the history is opened, so one history never ends up in two folders.
enum DamagedHistory {
    /// Holds the name of the folder the files are moving to, while they move.
    static let intentName = "damaged-set-aside"

    static func file(in folder: URL) -> URL { folder.appendingPathComponent("trackex.sqlite") }

    /// A saved move that could not be finished, so nothing may be opened.
    struct Unfinished: Error {
        let underlying: any Error
    }

    /// `resume` as an open does it; nil in tests that have no folder.
    static func resumeBeforeOpen(in folder: URL?) throws {
        guard let folder else { return }
        do { try resume(in: folder) } catch { throw Unfinished(underlying: error) }
    }

    /// Moves the database and SQLite's own files beside it into a folder of their own, where they stay until a reset.
    /// An earlier move that did not finish is finished instead, into the folder it chose.
    static func setAside(in folder: URL, now: Date = Date(), manager: FileManager = .default) throws {
        if try pending(in: folder) == nil {
            let stamp = "damaged-\(now.formatted(.iso8601.dateSeparator(.omitted).timeSeparator(.omitted)))"
            var name = stamp, copy = 1
            while manager.fileExists(atPath: folder.appendingPathComponent(name).path) {
                copy += 1
                name = "\(stamp)-\(copy)"
            }
            try save(name, in: folder)
        }
        try resume(in: folder, manager: manager)
    }

    /// Finishes a saved move; does nothing without one. Runs before every open of the history.
    static func resume(in folder: URL, manager: FileManager = .default) throws {
        guard let destination = try pending(in: folder) else { return }
        let aside = folder.appendingPathComponent(destination, isDirectory: true)
        let name = file(in: folder).lastPathComponent
        // The database goes last: once it is there the set is complete, and what lies at the source now is not part of it.
        if !manager.fileExists(atPath: aside.appendingPathComponent(name).path) {
            try manager.createDirectory(at: aside, withIntermediateDirectories: true)
            try synchronize(folder)
            // A journal left behind would be taken for the new database's own.
            for item in [name + "-journal", name + "-wal", name + "-shm", name] {
                let source = folder.appendingPathComponent(item)
                guard manager.fileExists(atPath: source.path) else { continue }
                // On the disk before the database follows: its journals must not be the ones a power cut loses.
                if item == name { try synchronize(aside) }
                try manager.moveItem(at: source, to: aside.appendingPathComponent(item))
            }
            try synchronize(aside)
            try synchronize(folder)
        }
        try manager.removeItem(at: folder.appendingPathComponent(intentName))
    }

    private static func pending(in folder: URL) throws -> String? {
        let data: Data
        do { data = try Data(contentsOf: folder.appendingPathComponent(intentName)) } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        guard let name = String(bytes: data, encoding: .utf8), name.hasPrefix("damaged-"), !name.contains("/") else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return name
    }

    /// The intent is on the disk before this returns: written beside its place, synced, renamed and the folder synced.
    private static func save(_ name: String, in folder: URL) throws {
        let intent = folder.appendingPathComponent(intentName)
        let written = intent.appendingPathExtension("new")
        try Data(name.utf8).write(to: written, options: [.completeFileProtectionUntilFirstUserAuthentication])
        try synchronize(written)
        guard rename(written.path, intent.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        try synchronize(folder)
    }

    private static func synchronize(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
}

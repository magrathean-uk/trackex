import Foundation

// Request bodies as the durable record of an upload whose result has not been settled. A file that no live task
// uses is evidence only: it is kept empty, so no position stays on the phone for it.
extension BackgroundBatchUploader {
    /// Removes those of `files` no task in `live` uses, except the bodies of the `keeping` batches (refused,
    /// still in flight), which are emptied: the file shows that no completion has arrived (`awaitsCompletion`).
    /// When those batches are not known (nil), every unused body is emptied and keeps its name, for a later
    /// sweep to sort. Nil `files`, a listing that failed, changes nothing. True when nothing is left to do.
    func sweepBodies(_ files: [URL]?, live: Set<String>, keeping: Set<Int64>?) -> Bool {
        lock.withLock {
            guard !stopped, let files else { return false }
            var done = keeping != nil
            for file in files where !live.contains(file.lastPathComponent) {
                if let keeping, !keeping.contains(where: { Self.isBody(file, of: $0) }) {
                    do {
                        try FileManager.default.removeItem(at: file)
                    } catch CocoaError.fileNoSuchFile {
                        // Its completion removed it meanwhile.
                    } catch {
                        done = false
                    }
                } else if !Self.emptyBody(file) {
                    done = false
                }
            }
            return done
        }
    }

    /// True while a completion for this batch is being settled, or a body file is left that no completion has
    /// removed: the session may no longer list the task and still report it. Both are read under one lock, and a
    /// completion is reserved before its body is touched, so one that arrives meanwhile is never missed.
    func awaitsCompletion(_ operation: Int64) -> Bool {
        lock.withLock {
            completing[operation] != nil || bodyFiles().contains { Self.isBody($0, of: operation) }
        }
    }

    /// Empties this batch's bodies. Only for a batch with no live task (`isUploading` is false).
    func emptyBodies(_ operation: Int64) {
        lock.withLock {
            guard !stopped else { return }
            for file in bodyFiles() where Self.isBody(file, of: operation) { Self.emptyBody(file) }
        }
    }

    /// Removes what is left of this batch's bodies, once it is settled without a completion.
    func removeBodies(_ operation: Int64) {
        lock.withLock {
            for file in bodyFiles() where Self.isBody(file, of: operation) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Truncates in place, so the file's name is there at every moment. A missing file is not created, and a
    /// failure leaves the file as it was and returns false.
    @discardableResult
    static func emptyBody(_ file: URL) -> Bool {
        truncate(file.path, 0) == 0 || errno == ENOENT
    }

    private static func isBody(_ file: URL, of operation: Int64) -> Bool {
        file.lastPathComponent.hasPrefix("batch-\(operation)-")
    }

    /// Nil when the folder cannot be listed. No folder yet, before the first upload, means no bodies.
    func listedBodies() -> [URL]? {
        do {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            return files.filter { $0.lastPathComponent.hasPrefix("batch-") }
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            return nil
        }
    }

    private func bodyFiles() -> [URL] { listedBodies() ?? [] }
}

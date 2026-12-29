import Foundation

// Request bodies as the durable record of an upload whose result has not been settled. A file that no live task
// uses is evidence only: it is kept empty, so no position stays on the phone for it.
extension BackgroundBatchUploader {
    /// Removes the bodies no task in `live` uses, except those of the `keeping` batches (refused, still in
    /// flight), which are emptied: the file shows that no completion has arrived (`awaitsCompletion`). Nil, when
    /// those batches are not known, changes nothing.
    func sweepBodies(live: Set<String>, keeping: Set<Int64>?) {
        lock.withLock {
            guard !stopped, let keeping else { return }
            for file in bodyFiles() where !live.contains(file.lastPathComponent) {
                if keeping.contains(where: { Self.isBody(file, of: $0) }) {
                    Self.emptyBody(file)
                } else {
                    try? FileManager.default.removeItem(at: file)
                }
            }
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
    /// failure leaves the file as it was.
    static func emptyBody(_ file: URL) {
        _ = truncate(file.path, 0)
    }

    private static func isBody(_ file: URL, of operation: Int64) -> Bool {
        file.lastPathComponent.hasPrefix("batch-\(operation)-")
    }

    private func bodyFiles() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix("batch-") }
    }
}

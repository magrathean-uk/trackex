import Foundation
import Synchronization
import TrackexCore

/// The `DiagnosticsLog` seam (interface 9): one JSON line `{t, device, build, commit, kind, fields}` per event,
/// appended to `diagnostics.jsonl` in `directory`. When the next line would take the file past `maxBytes`, the
/// file rotates to `diagnostics.1.jsonl` (older files shift up, the oldest beyond `maxRotatedFiles` is dropped).
/// `record` hands the event to a serial queue shared by every log on the same directory in this process, so it
/// never blocks the caller, never throws, and concurrent writers never interleave or lose lines.
/// The field vocabulary the pilot report reads is in `tools/pilot/README.md`.
public final class JSONLinesDiagnosticsLog: DiagnosticsLog {
    public static let currentFileName = "diagnostics.jsonl"

    public let directory: URL
    public let identity: BuildIdentity
    public let maxBytes: Int
    public let maxRotatedFiles: Int
    private let writer: DiagnosticsFileWriter

    public init(directory: URL, identity: BuildIdentity, maxBytes: Int = 4 * 1024 * 1024, maxRotatedFiles: Int = 4) {
        self.directory = directory.standardizedFileURL
        self.identity = identity
        self.maxBytes = max(1, maxBytes)
        self.maxRotatedFiles = max(1, maxRotatedFiles)
        writer = DiagnosticsFileWriter.shared(for: self.directory)
    }

    public func record(_ event: DiagnosticsEvent) {
        let identity = identity
        let limits = DiagnosticsFileWriter.Limits(maxBytes: maxBytes, maxRotatedFiles: maxRotatedFiles)
        writer.enqueue { state in
            guard !state.stopped else { return }
            state.append(DiagnosticsLine.encode(event, identity: identity), limits: limits)
        }
    }

    /// Retires the writers for this directory before removing it. The next log opens a fresh writer.
    public func stopWriting() { writer.stop() }

    /// Waits until every event recorded so far is on disk.
    public func flush() {
        writer.sync { state in state.synchronize() }
    }

    /// Like `flush`, but returns after `limit` even when the writer is stalled (for example on disk I/O):
    /// true when everything recorded so far is on disk. The flush keeps running on a background thread.
    @discardableResult
    public func flush(within limit: Duration) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let writer = writer
        DispatchQueue.global(qos: .userInitiated).async {
            writer.sync { state in state.synchronize() }
            done.signal()
        }
        let nanos = limit.components.seconds * 1_000_000_000 + limit.components.attoseconds / 1_000_000_000
        return done.wait(timeout: .now() + .nanoseconds(Int(nanos))) == .success
    }

    /// Every log file of this directory, oldest first.
    public func logFiles() -> [URL] {
        writer.sync { state in state.files(maxRotatedFiles: maxRotatedFiles) }
    }

    /// Writes one file for the share sheet holding every retained line, oldest first, and returns its URL. Every
    /// line loses its coordinates and zone fields (`LogStripping`), also those an older build wrote.
    public func exportFile(into exportDirectory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let name = "trackex-diagnostics-\(identity.device.rawValue)-\(identity.buildNumber)-\(identity.commit).jsonl"
        let target = exportDirectory.appendingPathComponent(DiagnosticsLine.safeFileName(name))
        return try writer.sync { state in
            guard !state.stopped else { throw CancellationError() }
            try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
            state.synchronize()
            var data = Data()
            for file in state.files(maxRotatedFiles: maxRotatedFiles) {
                let contents = try Data(contentsOf: file)
                if let lastNewline = contents.lastIndex(of: 0x0A) {
                    data.append(contentsOf: contents[...lastNewline])
                }
            }
            data = LogStripping.stripLines(data)
            try data.write(to: target, options: .atomic)
            return target
        }
    }
}

/// The JSON line of one event.
enum DiagnosticsLine {
    static func encode(_ event: DiagnosticsEvent, identity: BuildIdentity) -> Data {
        let time = event.time.formatted(
            Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: TimeZone(identifier: "UTC") ?? .gmt)
        )
        var line = "{\"t\":\(quoted(time)),\"device\":\(quoted(identity.device.rawValue))"
        line += ",\"build\":\(quoted(identity.buildNumber)),\"commit\":\(quoted(identity.commit))"
        line += ",\"kind\":\(quoted(event.kind.rawValue)),\"fields\":{"
        line += event.fields.keys.sorted().map { key in
            "\(quoted(key)):\(value(event.fields[key] ?? .bool(false)))"
        }.joined(separator: ",")
        line += "}}\n"
        return Data(line.utf8)
    }

    static func value(_ value: DiagnosticsValue) -> String {
        switch value {
        case .string(let string): quoted(string)
        case .int(let int): String(int)
        case .int64(let int): String(int)
        case .double(let double): double.isFinite ? "\(double)" : "null"
        case .bool(let bool): bool ? "true" : "false"
        }
    }

    static func quoted(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20:
                out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    static func safeFileName(_ name: String) -> String {
        String(name.map { $0.isLetter || $0.isNumber || "-_.".contains($0) ? $0 : "_" })
    }
}

/// Owns the files of one directory. Its state is touched only on `queue`.
final class DiagnosticsFileWriter: @unchecked Sendable {
    struct Limits: Sendable {
        var maxBytes: Int
        var maxRotatedFiles: Int
    }

    private static let registry = Mutex<[String: DiagnosticsFileWriter]>([:])

    static func shared(for directory: URL) -> DiagnosticsFileWriter {
        registry.withLock { writers in
            if let writer = writers[directory.path] { return writer }
            let writer = DiagnosticsFileWriter(directory: directory)
            writers[directory.path] = writer
            return writer
        }
    }

    private let queue: DispatchQueue
    private var state: State

    private init(directory: URL) {
        queue = DispatchQueue(label: "trackex.diagnostics.\(directory.lastPathComponent)")
        state = State(directory: directory)
    }

    func enqueue(_ work: @escaping @Sendable (inout State) -> Void) {
        queue.async { work(&self.state) }
    }

    func sync<T>(_ work: (inout State) throws -> T) rethrows -> T {
        try queue.sync { try work(&state) }
    }

    func stop() {
        Self.registry.withLock { writers in
            let path = sync { state in
                state.stop()
                return state.directory.path
            }
            if writers[path] === self { writers[path] = nil }
        }
    }

    struct State {
        let directory: URL
        private var handle: FileHandle?
        private var size = 0
        private(set) var stopped = false

        init(directory: URL) {
            self.directory = directory
        }

        var current: URL { directory.appendingPathComponent(JSONLinesDiagnosticsLog.currentFileName) }

        func rotated(_ index: Int) -> URL {
            directory.appendingPathComponent("diagnostics.\(index).jsonl")
        }

        func files(maxRotatedFiles: Int) -> [URL] {
            let all = (1...maxRotatedFiles).reversed().map(rotated) + [current]
            return all.filter { FileManager.default.fileExists(atPath: $0.path) }
        }

        mutating func append(_ line: Data, limits: Limits) {
            // A line over the whole file cap could only be kept by going past it: it is not written.
            guard line.count <= limits.maxBytes else { return }
            guard let handle = openIfNeeded() else { return }
            var target = handle
            if size > 0, size + line.count > limits.maxBytes {
                rotate(limits: limits)
                guard let reopened = openIfNeeded() else { return }
                target = reopened
            }
            do {
                try target.write(contentsOf: line)
                size += line.count
            } catch {
                close()
            }
        }

        mutating func synchronize() {
            try? handle?.synchronize()
        }

        mutating func stop() {
            stopped = true
            close()
        }

        private mutating func openIfNeeded() -> FileHandle? {
            if let handle { return handle }
            let manager = FileManager.default
            try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
            if !manager.fileExists(atPath: current.path) {
                manager.createFile(atPath: current.path, contents: nil)
            }
            guard let opened = try? FileHandle(forUpdating: current) else { return nil }
            do {
                let end = try opened.seekToEnd()
                let completeEnd = try lastCompleteLineEnd(in: opened, before: end)
                if completeEnd < end { try opened.truncate(atOffset: completeEnd) }
                try opened.seek(toOffset: completeEnd)
                handle = opened
                size = Int(completeEnd)
                return opened
            } catch {
                try? opened.close()
                return nil
            }
        }

        /// Search backwards in bounded reads so reopening a healthy log reads only its last block.
        private func lastCompleteLineEnd(in file: FileHandle, before end: UInt64) throws -> UInt64 {
            var offset = end
            while offset > 0 {
                let count = min(offset, 4_096)
                offset -= count
                try file.seek(toOffset: offset)
                guard let block = try file.read(upToCount: Int(count)), block.count == Int(count) else {
                    throw CocoaError(.fileReadUnknown)
                }
                if let newline = block.lastIndex(of: 0x0A) {
                    return offset + UInt64(newline + 1)
                }
            }
            return 0
        }

        private mutating func close() {
            try? handle?.close()
            handle = nil
            size = 0
        }

        private mutating func rotate(limits: Limits) {
            close()
            let manager = FileManager.default
            try? manager.removeItem(at: rotated(limits.maxRotatedFiles))
            for index in stride(from: limits.maxRotatedFiles - 1, through: 1, by: -1)
            where manager.fileExists(atPath: rotated(index).path) {
                try? manager.moveItem(at: rotated(index), to: rotated(index + 1))
            }
            try? manager.moveItem(at: current, to: rotated(1))
        }
    }
}

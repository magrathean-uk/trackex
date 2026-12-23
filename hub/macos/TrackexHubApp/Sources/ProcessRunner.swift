import Foundation
import os

struct ProcessResult {
    let status: Int32
    let output: String
    let error: String

    var succeeded: Bool { status == 0 }
    /// The last non-empty stderr line, for an error message.
    var reason: String {
        let line = error.split(separator: "\n").last.map(String.init) ?? ""
        return line.isEmpty ? "exit status \(status)" : line
    }
}

/// Runs a program to completion with a time limit; stdout and stderr are drained concurrently so
/// a chatty child never blocks on a full pipe.
enum ProcessRunner {
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 30) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()

        let outHandle = outPipe.fileHandleForReading, errHandle = errPipe.fileHandleForReading
        let outData = OSAllocatedUnfairLock(initialState: Data()), errData = OSAllocatedUnfairLock(initialState: Data())
        let readers = DispatchGroup()
        DispatchQueue.global().async(group: readers) {
            let data = outHandle.readDataToEndOfFile()
            outData.withLock { $0 = data }
        }
        DispatchQueue.global().async(group: readers) {
            let data = errHandle.readDataToEndOfFile()
            errData.withLock { $0 = data }
        }

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 5) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 5)
            }
            readers.wait()
            throw HubError("\(URL(fileURLWithPath: executable).lastPathComponent) did not finish within \(Int(timeout)) seconds.")
        }
        readers.wait()
        return ProcessResult(status: process.terminationStatus,
                             output: String(bytes: outData.withLock { $0 }, encoding: .utf8) ?? "",
                             error: String(bytes: errData.withLock { $0 }, encoding: .utf8) ?? "")
    }
}

import Foundation
import Testing
@testable import TrackexHubClient

@Suite("Bounded system completion")
struct BoundedCompletionTests {
    /// A sleep the test releases by hand.
    private final class Gate: Sendable {
        private let stream: AsyncStream<Void>
        private let continuation: AsyncStream<Void>.Continuation

        init() { (stream, continuation) = AsyncStream.makeStream(of: Void.self) }

        func wait(_ duration: Duration) async throws {
            for await _ in stream { break }
            try Task.checkCancellation()
        }

        func release() { continuation.yield(()) }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    @Test func theHandlerRunsOnceWhenTheWorkFinishesFirst() async {
        let gate = Gate()
        let calls = Counter()
        let completion = BoundedCompletion(limit: .seconds(20), sleep: { try await gate.wait($0) }, handler: { calls.increment() })
        completion.call()
        completion.call()
        gate.release()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(calls.value == 1)
    }

    @Test func theHandlerRunsAtTheLimitWhateverTheWorkIsDoing() async throws {
        let gate = Gate()
        let calls = Counter()
        let completion = BoundedCompletion(limit: .seconds(20), sleep: { try await gate.wait($0) }, handler: { calls.increment() })
        #expect(calls.value == 0)
        gate.release()
        try await eventually("the limit called the handler") { calls.value == 1 }
        completion.call()
        #expect(calls.value == 1, "a late finish does not call it again")
    }
}

@Suite("Background reply proof")
struct BackgroundReplyProofTests {
    @Test func aRedirectedTaskIsNotVerified() throws {
        let original = try #require(URL(string: "https://hub.example.test:8443/v1/ingest/overland"))
        let moved = try #require(URL(string: "https://elsewhere.example.test/v1/ingest/overland"))
        #expect(BackgroundBatchUploader.reachedOriginalURL(original: original, final: original))
        #expect(!BackgroundBatchUploader.reachedOriginalURL(original: original, final: moved))
        #expect(!BackgroundBatchUploader.reachedOriginalURL(original: original, final: nil))
        #expect(!BackgroundBatchUploader.reachedOriginalURL(original: nil, final: original))
    }
}

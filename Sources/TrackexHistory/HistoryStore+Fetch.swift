import Foundation
import TrackexCore
import TrackexStore

extension HistoryStore {
    /// `fetchAll` with `deadline` bounding only the wait for the first reply: nil when it passes with
    /// nothing received, after cancelling the request, so no fetch outlives the call. Once a page has
    /// arrived the deadline no longer applies and the rest is awaited. Cancelling the caller cancels both.
    func fetchAllRacing<Item>(
        cached: [PageRecord<Item>], fetch: @escaping PageFetch<Item>, within deadline: Duration
    ) async throws -> FetchedPages<Item>? {
        let reply = FirstReply()
        return try await withThrowingTaskGroup(of: FetchedPages<Item>?.self) { group in
            group.addTask { try await self.fetchAll(cached: cached, fetch: fetch, reply: reply) }
            group.addTask {
                try await Task.sleep(for: deadline)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { return nil }
            if let pages = first { return pages }
            // The deadline passed: give up only while nothing has been received.
            guard await reply.arrived, let rest = try await group.next() else { return nil }
            return rest
        }
    }

    /// Set once the first page of a read has arrived.
    actor FirstReply {
        private(set) var arrived = false
        func mark() { arrived = true }
    }

    /// Requests every page in cursor order. A 400 `invalid_cursor` after the first page (the hub's
    /// data changed between pages) restarts once from the first page without cached tags. A managed read also
    /// restarts, up to `continuationRestarts` times, when the hub refuses a cursor because its revision moved on.
    func fetchAll<Item>(
        cached: [PageRecord<Item>], fetch: PageFetch<Item>, mayRestart: Bool = true, reply: FirstReply? = nil,
        continuationRestarts: Int = 0
    ) async throws -> FetchedPages<Item> {
        var pages: [PageRecord<Item>] = []
        var partial = false
        var cursor: String?
        repeat {
            guard pages.count < Self.maxPages else { throw HubError.malformedReply }
            let index = pages.count
            let prior = index < cached.count && cached[index].cursor == cursor ? cached[index] : nil
            let requestedAt = clock()
            let result: HubResult<Fetched<Item>>
            do {
                result = try await fetch(cursor, prior?.etag)
            } catch HubError.rejected(status: 400, code: "invalid_cursor", message: _) where cursor != nil && mayRestart {
                return try await fetchAll(
                    cached: [], fetch: fetch, mayRestart: false, reply: reply, continuationRestarts: continuationRestarts)
            } catch HubError.rejected(status: 409, code: "history_recovery_changed", message: _)
                where cursor != nil && continuationRestarts > 0 {
                // The cursor was issued at a revision an upload has moved on since. The fresh first page checks the
                // identity and generation again, so a real recovery still fails there.
                return try await fetchAll(
                    cached: [], fetch: fetch, mayRestart: mayRestart, reply: reply,
                    continuationRestarts: continuationRestarts - 1)
            }
            switch result {
            case .notModified:
                // A 304 to a request without a tag is not a valid reply.
                guard var page = prior, page.etag != nil else { throw HubError.malformedReply }
                // The hub confirmed the cached page is its current state at this request.
                page.requestedAt = requestedAt
                pages.append(page)
            case let .fresh(fetched, etag):
                pages.append(PageRecord(cursor: cursor, etag: etag, requestedAt: requestedAt, items: fetched.items, next: fetched.next))
                partial = partial || fetched.partial
            }
            if index == 0 { await reply?.mark() }
            cursor = pages[index].next
        } while cursor != nil
        return FetchedPages(pages: pages, partial: partial)
    }
}

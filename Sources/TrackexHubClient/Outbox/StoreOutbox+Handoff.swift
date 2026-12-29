import TrackexStore

extension StoreOutbox {
    /// Cancels the upload tasks of rescued batches that are still recorded as to be cancelled, then starts their
    /// landing windows (`PhoneStore.cancelledHandoff`). Run at the start of a process and before a delete is sent, so
    /// an interruption between the rescue's acknowledgement and the window only makes the delete wait.
    func reconcileCancellations() async throws {
        for operation in try await store.pendingCancellations() {
            await uploader?.cancelUploads(operation)
            try Task.checkCancellation()
            try await store.cancelledHandoff(operation)
        }
    }
}

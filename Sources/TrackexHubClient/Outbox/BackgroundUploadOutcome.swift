import Foundation

/// What a finished background upload means for its batch.
enum BackgroundUploadOutcome: Sendable, Equatable {
    /// The hub replied exactly `{"result":"ok"}` over a pinned connection.
    case acknowledged
    /// A 4xx other than 401, 408, 425 and 429: the hub refused the batch, so it is quarantined.
    case rejected(code: String)
    /// A 2xx without proof that this task's own connection was pinned to the current pairing: the
    /// reply is not trusted, but nothing is wrong with the hub, so the outbox sends the batch once
    /// itself through the pinned foreground transport instead of backing off.
    case unverified
    /// A 4xx other than 401, 408, 425 and 429 without that proof: the refusal is not trusted, so it
    /// never splits or quarantines by itself. The outbox counts these per batch and takes the
    /// `StoreOutbox.maxUnverifiedRefusals`th as a refusal, so the same body cannot reach the hub
    /// without bound.
    case unverifiedRefusal
    /// A 5xx, a 401, a 408, 425 or 429, a reply that fails its schema, or any other reply on a
    /// connection whose pin was not verified.
    case failed
    /// No reply at all: the task ended before any response headers arrived. The hub may still be
    /// working on the request, so this says nothing about whether its points will land.
    case lost
}

import Foundation

/// The Watch's durable erase state. A completed command always returns its original receipt, even if
/// a newer command has since been started or completed. Only a pending command may erase on replay.
public struct WatchEraseCheckpoint: Codable, Sendable {
    public enum Decision: Equatable, Sendable {
        case erase
        case reply(WatchErase.Receipt)
    }

    public let request: WatchErase
    public private(set) var receipt: WatchErase.Receipt?
    // Optional so checkpoints written before receipt history was added still decode.
    private var previousReceipts: [UUID: WatchErase.Receipt]?

    public init(request: WatchErase, after previous: Self? = nil) {
        self.request = request
        previousReceipts = previous?.previousReceipts
        if let receipt = previous?.receipt {
            var receipts = previousReceipts ?? [:]
            receipts[receipt.id] = receipt
            previousReceipts = receipts
        }
    }

    public var isPending: Bool { receipt == nil }
    public var pending: WatchErase? { receipt == nil ? request : nil }

    public func decision(for command: WatchErase) -> Decision {
        if request.id == command.id, let receipt { return .reply(receipt) }
        if let receipt = previousReceipts?[command.id] { return .reply(receipt) }
        return .erase
    }

    @discardableResult
    public mutating func complete(at time: Date = Date()) -> WatchErase.Receipt {
        let receipt = WatchErase.Receipt(id: request.id, erasedAt: time)
        self.receipt = receipt
        return receipt
    }
}

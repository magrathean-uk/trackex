import Foundation

// What the zone editor does with a request to place a zone and with a save in flight (#310). Pure, so the
// rules are tested without the map or the model.

/// What a long press, or Add Zone Here, does depending on the draft that is open.
public enum ZoneDraftPlacement: Equatable, Sendable {
    /// No draft: a new zone starts there with its default name and radius.
    case openNew
    /// A new, unsaved draft: only its centre moves, so its name and radius survive.
    case moveCentre
    /// Nothing changes, and the owner is told why.
    case refuse(Refusal)

    public enum Refusal: Equatable, Sendable {
        /// A saved zone is open: placing another would replace the edit.
        case savedZoneOpen
        /// The first save of a new zone is in flight: its place cannot change.
        case savePending

        public var message: String {
            switch self {
            case .savedZoneOpen: "Save or cancel this zone before adding another."
            case .savePending: "Wait for this zone to finish saving."
            }
        }
    }

    public static func decide(hasDraft: Bool, isNewDraft: Bool, firstSavePending: Bool) -> ZoneDraftPlacement {
        if firstSavePending { return .refuse(.savePending) }
        guard hasDraft else { return .openNew }
        return isNewDraft ? .moveCentre : .refuse(.savedZoneOpen)
    }
}

/// Where the editor's save is, in words that never suggest a write in flight can be undone from the panel.
public enum ZoneSaveStatus: Equatable, Sendable {
    case idle
    case saving
    /// The last save failed; the draft is kept as edited.
    case failed

    public var saveTitle: String {
        switch self {
        case .idle: "Save"
        case .saving: "Saving"
        case .failed: "Try Saving Again"
        }
    }

    /// Cancel closes the draft only. While a write is in flight it is off: it could not stop the write.
    public var allowsCancel: Bool { self != .saving }

    /// Delete is off while a write is in flight, for the same reason.
    public var allowsDelete: Bool { self != .saving }

    public var allowsSave: Bool { self != .saving }

    /// The line beside the buttons while a write is in flight, and after a failure.
    public func note(isNewZone: Bool) -> String? {
        switch self {
        case .idle: nil
        case .saving:
            isNewZone
                ? "Saving the zone. It cannot be cancelled once sent."
                : "Saving your changes. They cannot be cancelled once sent."
        case .failed: "The zone was not saved. Your changes are kept here. Try again, or cancel to discard them."
        }
    }
}

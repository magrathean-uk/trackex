import Foundation

extension ShellLauncher {
    /// How long background session events wait for a build before the system's completion is called.
    static let sessionEventsWait: Duration = .seconds(20)

    /// The model. Only for callers that run once it exists (the window shows `RootView` only then, and the
    /// feature entries launch from it).
    func requireModel() -> AppModel {
        guard let model else { fatalError("trackex used its model before the store was open") }
        return model
    }
}

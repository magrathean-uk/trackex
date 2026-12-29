import Foundation

extension ShellLauncher {
    /// The model. Only for callers that run once it exists (the window shows `RootView` only then, and the
    /// feature entries launch from it).
    func requireModel() -> AppModel {
        guard let model else { fatalError("trackex used its model before the store was open") }
        return model
    }
}

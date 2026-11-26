import Foundation
import Network
import TrackexCore

/// Only fixed metadata is recorded: never request bodies, URLs or error descriptions.
struct TransferDiagnostics: Sendable {
    let log: (any DiagnosticsLog)?
    private let path: TransferNetworkPath

    init(log: (any DiagnosticsLog)?) {
        self.log = log
        path = TransferNetworkPath(enabled: log != nil)
    }

    func record(_ event: String, operation: Int64? = nil, fields: [String: DiagnosticsValue] = [:]) {
        var fields = fields
        fields["event"] = .string(event)
        if let operation { fields["operation_id"] = .string(String(operation)) }
        log?.record(DiagnosticsEvent(kind: .transfer, fields: fields))
    }

    func failure(_ error: Error? = nil) -> [String: DiagnosticsValue] {
        var fields = path.fields
        if let error {
            let error = error as NSError
            fields["error_domain"] = .string(error.domain)
            fields["error_code"] = .int(error.code)
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                fields["underlying_error_domain"] = .string(underlying.domain)
                fields["underlying_error_code"] = .int(underlying.code)
            }
        }
        return fields
    }
}

private final class TransferNetworkPath: Sendable {
    private let monitor: NWPathMonitor
    init(enabled: Bool) {
        monitor = NWPathMonitor()
        guard enabled else { return }
        monitor.pathUpdateHandler = { _ in }
        monitor.start(queue: DispatchQueue(label: "trackex.transfer-path"))
    }

    var fields: [String: DiagnosticsValue] {
        let path = monitor.currentPath
        return [
            "path_status": .string(path.status == .satisfied ? "satisfied" : "unsatisfied"),
            "interface": .string(path.usesInterfaceType(.wifi) ? "wifi" :
                path.usesInterfaceType(.cellular) ? "cellular" : "other"),
            "vpn_hint": .bool(path.usesInterfaceType(.other))
        ]
    }

    deinit { monitor.cancel() }
}

extension Duration {
    var timeInterval: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

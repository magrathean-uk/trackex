import AppKit

/// With a `--verb` argument the app runs headless (support and the package test); otherwise it
/// starts the menu-bar app.
enum HeadlessCommand {
    static let usage = """
    usage: "Trackex Hub" --install [--keep-awake] | --start | --stop | --status | --invite
                         | --print-plist [--keep-awake] | --remove-service | --delete-data --yes
    """

    static func run(_ arguments: [String]) -> Int32 {
        do {
            let service = HubService(env: try HubEnvironment.current())
            switch arguments {
            case ["--install"], ["--install", "--keep-awake"]:
                try service.start(keepAwake: arguments.contains("--keep-awake"))
            case ["--start"]:
                try service.start()
            case ["--stop"]:
                try service.stop()
            case ["--status"]:
                print(try statusJSON(service))
            case ["--invite"]:
                print(try service.invite().line)
            case ["--print-plist"], ["--print-plist", "--keep-awake"]:
                let plist = service.propertyList(keepAwake: arguments.contains("--keep-awake"))
                let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                print(String(bytes: data, encoding: .utf8) ?? "", terminator: "")
            case ["--remove-service"]:
                try service.removeService()
            case ["--delete-data", "--yes"]:
                try service.deleteData()
            default:
                FileHandle.standardError.write(Data((usage + "\n").utf8))
                return 2
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("Trackex Hub: \(error)\n".utf8))
            return 1
        }
    }

    private static func statusJSON(_ service: HubService) throws -> String {
        var object: [String: Any] = [
            "label": service.env.label,
            "installed": service.isInstalled,
            "loaded": service.isLoaded,
            "keep_awake": service.keepAwakeInstalled,
            "hub_binary": service.env.hubBinary.path,
            "foreign_owner": service.foreignOwner() ?? NSNull()
        ]
        if let line = service.statusLine(),
           let hub = try? JSONSerialization.jsonObject(with: Data(line.utf8)) {
            object["hub"] = hub
        } else {
            object["hub"] = NSNull()
        }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(bytes: data, encoding: .utf8) ?? ""
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if let first = arguments.first, first.hasPrefix("--") {
    exit(HeadlessCommand.run(arguments))
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()

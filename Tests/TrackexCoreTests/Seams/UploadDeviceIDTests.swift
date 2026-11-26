import Foundation
import Testing
import TrackexCore

@Suite("Contract.uploadDeviceID (DEC-054)")
struct UploadDeviceIDTests {
    @Test(arguments: PointSource.allCases)
    func importsGoOutAsImportAndLiveSourcesUnderTheInstall(_ source: PointSource) {
        let expected: String = switch source {
        case .health, .gpx, .timeline: "import"
        case .phone, .watch, .overland: "install-1"
        }
        #expect(Contract.uploadDeviceID(for: source, install: "install-1") == expected)
    }

    /// DEC-059: a watch point goes out under the watch install it came from; phone points keep the phone install.
    @Test(arguments: PointSource.allCases)
    func watchPointsGoOutUnderTheirWatchInstall(_ source: PointSource) {
        let expected: String = switch source {
        case .health, .gpx, .timeline: "import"
        case .watch: "watch-1"
        case .phone, .overland: "install-1"
        }
        #expect(Contract.uploadDeviceID(for: source, install: "install-1", watchInstall: "watch-1") == expected)
    }

    @Test func anUploadIdentityMapsEachWatchPointByTimestamp() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        func point(_ source: PointSource, _ offset: TimeInterval) -> Point {
            Point(timestamp: t + offset, utcOffsetMinutes: 0, latitude: 50, longitude: 10, altitude: nil,
                  horizontalAccuracy: 5, speed: 1, course: 0, source: source)
        }
        let identity = UploadIdentity(install: "phone", watchInstalls: [t: "watch-a", t + 1: "watch-b"])
        #expect(identity.deviceID(for: point(.watch, 0)) == "watch-a")
        #expect(identity.deviceID(for: point(.watch, 1)) == "watch-b")
        #expect(identity.deviceID(for: point(.watch, 2)) == "phone", "a watch point stored before DEC-059")
        #expect(identity.deviceID(for: point(.phone, 0)) == "phone")
        #expect(identity.deviceID(for: point(.gpx, 1)) == "import")
    }

    @Test func theImportIdentifierIsTheContractLiteral() {
        #expect(Contract.importDeviceID == "import")
    }
}

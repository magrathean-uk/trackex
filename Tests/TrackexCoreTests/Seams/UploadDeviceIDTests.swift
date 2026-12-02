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

    @Test func anUploadIdentityUsesEachPointsOwnership() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        func point(_ source: PointSource, _ id: String? = nil) -> Point {
            Point(timestamp: t, utcOffsetMinutes: 0, latitude: 50, longitude: 10, altitude: nil,
                  horizontalAccuracy: 5, speed: 1, course: 0, source: source, uploadDeviceID: id)
        }
        let identity = UploadIdentity(install: "phone")
        #expect(identity.deviceID(for: point(.watch, "watch-a")) == "watch-a")
        #expect(identity.deviceID(for: point(.watch, "watch-b")) == "watch-b")
        #expect(identity.deviceID(for: point(.watch)) == "phone")
        #expect(identity.deviceID(for: point(.phone)) == "phone")
        #expect(identity.deviceID(for: point(.gpx)) == "import")
        #expect(identity.deviceID(for: point(.phone, "original-phone")) == "original-phone")
    }

    @Test func theImportIdentifierIsTheContractLiteral() {
        #expect(Contract.importDeviceID == "import")
    }
}

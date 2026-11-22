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

    @Test func theImportIdentifierIsTheContractLiteral() {
        #expect(Contract.importDeviceID == "import")
    }
}

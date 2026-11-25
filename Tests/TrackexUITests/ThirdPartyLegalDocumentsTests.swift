// Source: teslatlas-service (app/TesatlasTests/ThirdPartyLegalDocumentsTests.swift), AGPL-3.0-only, adapted.
import Foundation
import Testing
@testable import TrackexUI

@Suite struct ThirdPartyLegalDocumentsTests {
    @Test(arguments: [
        "",
        "one line",
        "a\nb\n\nc\n",
        "crlf\r\nline\r\n\r\nnext\r\n",
        String(repeating: "x\n", count: 200),
        String(repeating: "para line\n", count: 20) + "\n" + String(repeating: "more\n", count: 5)
    ])
    func textBlocksRoundTripExactly(_ text: String) {
        let blocks = ThirdPartyLegalDocuments.textBlocks(text, preferredLinesPerBlock: 4, maximumLinesPerBlock: 16)
        #expect(blocks.joined(separator: "\n") == text)
        #expect(blocks.allSatisfy { $0.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).count <= 16 })
    }

    @Test func bundledInventoryListsTheAppPackagesAlphabeticallyWithTheirTexts() throws {
        guard case let .content(components) = ThirdPartyLegalDocuments.loadSoftwareInventory() else {
            Issue.record("bundled inventory unavailable")
            return
        }
        #expect(components.map(\.name) == ["CoreGPX", "GRDB.swift"])
        let grdb = try #require(components.last)
        #expect(grdb.version == "7.9.0")
        #expect(grdb.licenceName == "MIT")
        #expect(grdb.sourceURL?.absoluteString == "https://github.com/groue/GRDB.swift")
        #expect(grdb.licenceText?.contains("Permission is hereby granted") == true)
    }

    @Test func bundledNoticesLoad() {
        guard case let .content(text) = ThirdPartyLegalDocuments.load(.notices) else {
            Issue.record("bundled notices unavailable")
            return
        }
        #expect(text.hasPrefix("# Trackex app third-party notices"))
    }

    @Test func aMissingFileIsUnavailableNotACrash() throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        let bundle = try #require(Bundle(url: empty))
        for document in ThirdPartyLegalDocument.allCases {
            #expect(ThirdPartyLegalDocuments.load(document, bundle: bundle) == .unavailable(document.unavailableMessage))
        }
        #expect(ThirdPartyLegalDocuments.loadSoftwareInventory(bundle: bundle)
            == .unavailable(ThirdPartyLegalDocument.sbom.unavailableMessage))
    }

    private func component(_ name: String, _ licence: String) throws -> ThirdPartySoftwareComponent {
        let json = #"{"name":"\#(name)","version":"1.0.0","licenses":[{"license":{"name":"\#(licence)"}}]}"#
        return try JSONDecoder().decode(ThirdPartySoftwareComponent.self, from: Data(json.utf8))
    }

    @Test func familiesComeFromTheSPDXExpression() throws {
        let dual = try component("ring", "MIT OR Apache-2.0")
        let slash = try component("old", "MIT/Apache-2.0")
        let isc = try component("rustls", "Apache-2.0 OR ISC OR MIT")
        #expect(dual.licenceFamilies == ["MIT", "Apache-2.0"])
        #expect(slash.licenceFamilies == ["MIT", "Apache-2.0"])
        #expect(ThirdPartyLegalDocuments.licenceFamilies(in: [dual, isc]) == ["Apache-2.0", "ISC", "MIT"])
    }

    @Test func searchAndFamilyFilterCombine() throws {
        let all = try [component("GRDB.swift", "MIT"), component("ring", "Apache-2.0 AND ISC"), component("Résumé", "ISC")]
        #expect(ThirdPartyLegalDocuments.filter(all, search: "", family: nil).map(\.name) == ["GRDB.swift", "ring", "Résumé"])
        #expect(ThirdPartyLegalDocuments.filter(all, search: "grdb", family: nil).map(\.name) == ["GRDB.swift"])
        #expect(ThirdPartyLegalDocuments.filter(all, search: "resume", family: nil).map(\.name) == ["Résumé"])
        #expect(ThirdPartyLegalDocuments.filter(all, search: " ", family: "ISC").map(\.name) == ["ring", "Résumé"])
        #expect(ThirdPartyLegalDocuments.filter(all, search: "isc", family: "MIT").isEmpty)
    }

    @Test func aComponentWithoutLicenceDataSaysWhereToLook() throws {
        let bare = try JSONDecoder().decode(ThirdPartySoftwareComponent.self, from: Data(#"{"name":"x","version":"1"}"#.utf8))
        #expect(bare.licenceName == "Licence in the bundled notices")
        #expect(bare.licenceText == nil)
        #expect(bare.sourceURL == nil)
    }
}

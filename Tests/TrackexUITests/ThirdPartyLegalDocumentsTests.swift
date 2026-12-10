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

/// The Licences screens' text shaping, background loading and Trackex's own links (B5b).
@Suite struct LicencesScreenSupportTests {
    @Test func proseReflowsIntoParagraphsWithoutLosingWords() {
        #expect(ThirdPartyLegalDocuments.paragraphs("").isEmpty)
        #expect(ThirdPartyLegalDocuments.paragraphs("\n \n").isEmpty)
        let text = "MIT License\n\nCopyright (c) 2018 Someone\n\nPermission is hereby granted,\n  free of charge,\r\n"
            + "to any person\n\n\n  0. Definitions.  \n"
        #expect(ThirdPartyLegalDocuments.paragraphs(text) == [
            "MIT License",
            "Copyright (c) 2018 Someone",
            "Permission is hereby granted, free of charge, to any person",
            "0. Definitions."
        ])
    }

    @Test func theBundledPackageLicencesReflow() throws {
        guard case let .content(components) = ThirdPartyLegalDocuments.loadSoftwareInventory() else {
            Issue.record("bundled inventory unavailable")
            return
        }
        for component in components {
            let text = try #require(component.licenceText, "\(component.name) carries its licence text")
            let paragraphs = ThirdPartyLegalDocuments.paragraphs(text)
            #expect(paragraphs.contains { $0.hasPrefix("Copyright") }, "\(component.name) keeps its own copyright line")
            #expect(paragraphs.allSatisfy { !$0.contains("\n") })
            let words = { (string: String) in string.split { $0.isWhitespace } }
            #expect(paragraphs.flatMap(words) == words(text), "\(component.name): every word kept, in order")
        }
    }

    @Test func repositoryNamesComeFromTheSourceURL() throws {
        func component(_ url: String?) throws -> ThirdPartySoftwareComponent {
            let refs = url.map { #","externalReferences":[{"type":"vcs","url":"\#($0)"}]"# } ?? ""
            let json = #"{"name":"x","version":"1"\#(refs)}"#
            return try JSONDecoder().decode(ThirdPartySoftwareComponent.self, from: Data(json.utf8))
        }
        #expect(try component("https://github.com/groue/GRDB.swift").repositoryName == "groue/GRDB.swift")
        #expect(try component("https://github.com/vincentneo/CoreGPX.git/").repositoryName == "vincentneo/CoreGPX")
        #expect(try component("https://example.org").repositoryName == "example.org")
        #expect(try component(nil).repositoryName == nil)
    }

    @Test func textLoadsInTheBackgroundInEitherStyle() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let licence = "Preamble line one\nline two\n\nSecond paragraph\n"
        try licence.write(to: folder.appendingPathComponent("LICENSE"), atomically: true, encoding: .utf8)
        let bundle = try #require(Bundle(url: folder))

        let prose = await ThirdPartyLegalDocuments.loadTextInBackground(.trackexLicence, style: .prose, bundle: bundle)
        #expect(prose == .content(["Preamble line one line two", "Second paragraph"]))
        let exact = await ThirdPartyLegalDocuments.loadTextInBackground(.trackexLicence, style: .exact, bundle: bundle)
        guard case let .content(blocks) = exact else {
            Issue.record("exact text unavailable")
            return
        }
        #expect(blocks.joined(separator: "\n") == licence)
        let missing = await ThirdPartyLegalDocuments.loadTextInBackground(.attribution, style: .exact, bundle: bundle)
        #expect(missing == .unavailable(ThirdPartyLegalDocument.attribution.unavailableMessage))
    }

    @Test func inventoryLoadsInTheBackground() async {
        let loaded = await ThirdPartyLegalDocuments.loadSoftwareInventoryInBackground()
        #expect(loaded == ThirdPartyLegalDocuments.loadSoftwareInventory())
        guard case let .content(components) = loaded else {
            Issue.record("bundled inventory unavailable")
            return
        }
        #expect(components.map(\.name) == ["CoreGPX", "GRDB.swift"])
    }

    /// The About rows open the pages App Store Connect lists, and the card's copyright matches NOTICE.
    @Test func trackexLinksMatchTheLegalRecords() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let urls = try String(contentsOf: root.appendingPathComponent("docs/legal/app-store-urls.md"), encoding: .utf8)
        #expect(urls.contains("| Privacy Policy URL | \(TrackexLegal.privacyURL.absoluteString) |"))
        #expect(urls.contains("| Support URL | \(TrackexLegal.supportURL.absoluteString) |"))
        let notice = try String(contentsOf: root.appendingPathComponent("NOTICE"), encoding: .utf8)
        #expect(notice.contains("Copyright \u{00A9} 2026 MAGRATHEAN UK LTD"))
        #expect(TrackexLegal.copyrightLine == "\u{00A9} 2026 Magrathean UK Ltd")
        #expect(TrackexLegal.copyrightLine.uppercased() == "\u{00A9} 2026 MAGRATHEAN UK LTD")
        #expect(notice.contains("Trackex is licensed under \(TrackexLegal.spdx)"))
        #expect(TrackexLegal.sourceCodeURL.scheme == "https")
        #expect(notice.contains(TrackexLegal.sourceCodeURL.absoluteString))
    }
}

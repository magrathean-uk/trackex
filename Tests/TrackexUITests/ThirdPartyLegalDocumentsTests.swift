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
        #expect(components.map(\.name) == ["GRDB.swift", "sentry-cocoa"])
        let grdb = try #require(components.first { $0.name == "GRDB.swift" })
        #expect(grdb.version == "7.12.1")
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

    /// The page's last section is the last thing in the file, and the blocks the page is built from end with it:
    /// nothing after the final heading is cut off. The UI test scrolls to this same heading at large text.
    @Test func bundledNoticesEndWithTheirLastSection() throws {
        guard case let .content(notices) = ThirdPartyLegalDocuments.load(.notices) else {
            Issue.record("bundled notices unavailable")
            return
        }
        let last = try #require(notices.split(separator: "\n").last { $0.hasPrefix("## ") })
        #expect(last == "## SentryCrash - Apple-originated code (APSL 2.0)", "AppUITests scrolls to this heading")
        let blocks = ThirdPartyLegalDocuments.textBlocks(notices, preferredLinesPerBlock: 4, maximumLinesPerBlock: 16)
        #expect(blocks.joined(separator: "\n") == notices)
        #expect(blocks.last?.isEmpty == false)
    }

    /// The notices page shows ThirdPartyNotices in full: every package in the inventory is listed there at its
    /// version and licence, and its licence text is there word for word. A package with several licence files
    /// (sentry-cocoa: LICENSE.md and THIRD_PARTY_NOTICES.md) has them joined in the inventory but under their own
    /// headings in the notices, so the text is compared paragraph by paragraph, in order and each time it occurs.
    /// Only the package's own sections count: another package's copy of the same licence does not stand in for one.
    @Test func bundledNoticesCoverEveryPackageInTheInventory() throws {
        guard case let .content(notices) = ThirdPartyLegalDocuments.load(.notices),
              case let .content(components) = ThirdPartyLegalDocuments.loadSoftwareInventory() else {
            Issue.record("bundled notices or inventory unavailable")
            return
        }
        #expect(!components.isEmpty)
        let words = Self.words(notices)
        for component in components {
            let entry = "- \(component.name) \(component.version): \(component.licenceName)"
            #expect(notices.contains(entry), "\(component.name) is listed in the notices")
            let text = try #require(component.licenceText, "\(component.name) carries its licence text")
            let paragraphs = Self.paragraphs(text)
            #expect(!paragraphs.isEmpty)
            let sections = Self.licenceSections(of: entry, in: words)
            let missing = Self.firstParagraph(of: paragraphs, notInOrderIn: sections)
            #expect(missing == nil, "\(component.name): its licence text is in the notices, in order")
        }
    }

    /// The comparison above, on a text that repeats a paragraph as sentry-cocoa's does.
    @Test func noticeParagraphsAreComparedInOrderAndAsOftenAsTheyOccur() {
        let paragraphs = Self.paragraphs("First\nnotice\n\nGrant\n\n\nSecond notice\n\nGrant\n")
        #expect(paragraphs == ["First notice", "Grant", "Second notice", "Grant"])
        let missing = { (notices: String) in
            Self.firstParagraph(of: paragraphs, notInOrderIn: Self.words(notices))
        }
        #expect(missing("First notice\n\nGrant\n\nSecond notice\n\nGrant") == nil)
        #expect(missing("# A\n\nFirst notice\n\nGrant\n\n# B\n\nSecond\nnotice\n\nGrant\n\n# C") == nil, "headings between")
        #expect(missing("Grant\n\nSecond notice\n\nGrant\n\nFirst notice") == "Grant", "reversed")
        #expect(missing("First notice\n\nGrant\n\nGrant") == "Second notice", "omitted")
        #expect(missing("First notice\n\nGrant\n\nSecond notice") == "Grant", "one copy where two are required")
    }

    @Test func aPackageIsComparedWithItsOwnNoticeSectionsOnly() {
        let hashes = ["aaaaaaaaaaaa", "bbbbbbbbbbbb", "cccccccccccc"]
        let notices = Self.words("""
        - One 1.0: MIT. Licence files: LICENSE (text \(hashes[2])); NOTICE (text \(hashes[0])).
        - Two 1.0: MIT. Licence files: LICENSE (text \(hashes[1])).

        ### Text \(hashes[0])

        Extra

        ### Text \(hashes[1])

        Grant

        ### Text \(hashes[2])

        First
        """)
        let one = Self.licenceSections(of: "- One 1.0: MIT", in: notices)
        #expect(Self.firstParagraph(of: ["First", "Extra"], notInOrderIn: one) == nil, "in the order its line names them")
        #expect(Self.firstParagraph(of: ["First", "Grant"], notInOrderIn: one) == "Grant", "the other package's text")
        #expect(Self.licenceSections(of: "- Three 1.0: MIT", in: notices).isEmpty)
    }

    /// `string` with every run of whitespace as one space, so line wraps do not count.
    private static func words(_ string: String) -> String {
        string.split { $0.isWhitespace }.joined(separator: " ")
    }

    private static func paragraphs(_ text: String) -> [String] {
        text.components(separatedBy: "\n\n").map(words).filter { !$0.isEmpty }
    }

    /// The licence texts of the package listed as `entry` in `notices` (already `words`), in the order its line names
    /// them by hash: "Licence files: LICENSE (text 0123456789ab)" stands for the section "### Text 0123456789ab".
    private static func licenceSections(of entry: String, in notices: String) -> String {
        let parts = notices.components(separatedBy: " ### Text ")
        guard let start = parts[0].range(of: entry)?.upperBound else { return "" }
        let line = parts[0][start...].components(separatedBy: " - ")[0]
        let hashes = line.components(separatedBy: "(text ").dropFirst().map { $0.prefix(12) }
        return hashes.compactMap { hash in parts.dropFirst().first { $0.hasPrefix(hash) } }.joined(separator: " ")
    }

    /// The first of `paragraphs` that `notices` (already `words`) does not hold after the one before it, or nil when
    /// all are there in order. Other text, such as a heading, may stand between two paragraphs.
    private static func firstParagraph(of paragraphs: [String], notInOrderIn notices: String) -> String? {
        var rest = notices[...]
        for paragraph in paragraphs {
            guard let found = rest.range(of: paragraph) else { return paragraph }
            rest = rest[found.upperBound...]
        }
        return nil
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
        #expect(try component("https://github.com/groue/GRDB.swift.git/").repositoryName == "groue/GRDB.swift")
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
        #expect(components.map(\.name) == ["GRDB.swift", "sentry-cocoa"])
    }

    /// The About rows open the pages App Store Connect lists, and the licence the Licences list names matches NOTICE.
    @Test func trackexLinksMatchTheLegalRecords() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let urls = try String(contentsOf: root.appendingPathComponent("docs/legal/app-store-urls.md"), encoding: .utf8)
        #expect(urls.contains("| Privacy Policy URL | \(TrackexLegal.privacyURL.absoluteString) |"))
        #expect(urls.contains("| Support URL | \(TrackexLegal.supportURL.absoluteString) |"))
        let notice = try String(contentsOf: root.appendingPathComponent("NOTICE"), encoding: .utf8)
        #expect(notice.contains("Copyright \u{00A9} 2026 MAGRATHEAN UK LTD"))
        #expect(notice.contains("Trackex is licensed under \(TrackexLegal.spdx)"))
        #expect(TrackexLegal.sourceCodeURL.scheme == "https")
        #expect(notice.contains(TrackexLegal.sourceCodeURL.absoluteString))
    }
}

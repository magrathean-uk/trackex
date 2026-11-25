// Source: teslatlas-service (app/Tesatlas/Core/Legal/ThirdPartyLegalDocuments.swift), AGPL-3.0-only, adapted:
// the Trackex licence and NOTICE join the notices and SBOM, the inventory carries licence texts and families.
import Foundation

/// A legal text the Licences screens show. Everything is bundled and read offline: the Trackex licence and
/// NOTICE ship in the app bundle (project.yml), the generated third-party files in TrackexUI's resources
/// (scripts/generate-third-party-legal.py).
public enum ThirdPartyLegalDocument: CaseIterable, Equatable, Sendable {
    case trackexLicence
    case attribution
    case notices
    case sbom

    var resourceName: String {
        switch self {
        case .trackexLicence: "LICENSE"
        case .attribution: "NOTICE"
        case .notices: "ThirdPartyNotices"
        case .sbom: "ThirdPartySBOM"
        }
    }

    var resourceExtension: String? {
        switch self {
        case .trackexLicence, .attribution: nil
        case .notices: "md"
        case .sbom: "json"
        }
    }

    /// Where the file ships when no bundle is given.
    var defaultBundle: Bundle {
        switch self {
        case .trackexLicence, .attribution: .main
        case .notices, .sbom: .module
        }
    }

    public var unavailableMessage: String {
        switch self {
        case .trackexLicence: "The Trackex licence is not bundled with this build."
        case .attribution: "The notices file is not bundled with this build."
        case .notices: "The open-source notices are not bundled with this build."
        case .sbom: "The open-source component list is not bundled with this build."
        }
    }

    public var unreadableMessage: String {
        switch self {
        case .trackexLicence: "The Trackex licence could not be read."
        case .attribution: "The notices file could not be read."
        case .notices: "The open-source notices could not be read."
        case .sbom: "The open-source component list could not be read."
        }
    }
}

public enum ThirdPartyLegalDocumentLoadResult: Equatable, Sendable {
    case content(String)
    case unavailable(String)
}

/// A CycloneDX `license` object: an SPDX id or a name, and optionally the licence text.
struct CycloneDXLicence: Decodable, Hashable, Sendable {
    struct Text: Decodable, Hashable, Sendable { let content: String? }
    let id: String?
    let name: String?
    let text: Text?
}

/// One open-source component from the bundled CycloneDX inventory.
public struct ThirdPartySoftwareComponent: Decodable, Identifiable, Hashable, Sendable {
    struct LicenseEntry: Decodable, Hashable, Sendable {
        let license: CycloneDXLicence?
    }
    struct ExternalReference: Decodable, Hashable, Sendable {
        let type: String
        let url: String
    }

    public let name: String
    public let version: String
    let licenses: [LicenseEntry]?
    let externalReferences: [ExternalReference]?

    public var id: String { "\(name)-\(version)" }

    /// The SPDX expression, for example "MIT" or "MIT OR Apache-2.0".
    public var licenceName: String {
        let names = (licenses ?? []).compactMap { $0.license?.id ?? $0.license?.name }
        return names.isEmpty ? "Licence in the bundled notices" : names.joined(separator: " OR ")
    }

    /// The SPDX identifiers in the expression, for the licence-family filter.
    public var licenceFamilies: Set<String> {
        let operators: Set<String> = ["AND", "OR", "WITH"]
        let tokens = licenceName.split { $0 == " " || $0 == "(" || $0 == ")" || $0 == "/" }.map(String.init)
        return Set(tokens.filter { !operators.contains($0.uppercased()) })
    }

    /// The package's own licence files, as bundled in the inventory; nil when it carries none.
    public var licenceText: String? {
        let texts = (licenses ?? []).compactMap { $0.license?.text?.content }.filter { !$0.isEmpty }
        return texts.isEmpty ? nil : texts.joined(separator: "\n\n")
    }

    public var sourceURL: URL? {
        externalReferences?.first { $0.type == "vcs" }.flatMap { URL(string: $0.url) }
    }

    /// The repository as the detail page names it, "owner/name" for a forge URL; nil without a source URL.
    public var repositoryName: String? {
        guard let url = sourceURL else { return nil }
        var path = url.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        path = String(path.drop { $0 == "/" })
        return path.isEmpty ? url.host : path
    }
}

/// How a legal text is shown: prose reflowed into paragraphs in body text, or exact in monospaced blocks.
public enum ThirdPartyLegalTextStyle: Sendable {
    /// Paragraphs, hard line wraps joined (`ThirdPartyLegalDocuments.paragraphs`), for licence prose.
    case prose
    /// The file exactly as written (`ThirdPartyLegalDocuments.textBlocks`), for tables, hashes and identifiers.
    case exact
}

/// A legal text split for lazy rendering, or why it cannot be shown.
public enum ThirdPartyLegalTextLoadResult: Equatable, Sendable {
    case content([String])
    case unavailable(String)
}

public enum ThirdPartySoftwareInventoryLoadResult: Equatable, Sendable {
    case content([ThirdPartySoftwareComponent])
    case unavailable(String)
}

/// Loading and shaping for the Licences screens. Every function is synchronous file work: call it off the
/// main actor (the screens load in a detached task) and render the text blocks lazily.
public enum ThirdPartyLegalDocuments {
    public static func load(_ document: ThirdPartyLegalDocument, bundle: Bundle? = nil) -> ThirdPartyLegalDocumentLoadResult {
        let bundle = bundle ?? document.defaultBundle
        let url = bundle.url(forResource: document.resourceName, withExtension: document.resourceExtension)
            ?? bundle.url(forResource: document.resourceName, withExtension: document.resourceExtension, subdirectory: "Resources")
        guard let url else { return .unavailable(document.unavailableMessage) }
        do {
            return .content(try String(contentsOf: url, encoding: .utf8))
        } catch {
            return .unavailable(document.unreadableMessage)
        }
    }

    /// Splits a legal text into display blocks for lazy rendering.
    ///
    /// Blocks end after a blank line once they hold `preferredLinesPerBlock` lines, or unconditionally at
    /// `maximumLinesPerBlock`. No character is added, removed or reordered: `blocks.joined(separator: "\n")`
    /// reproduces `text` exactly.
    public static func textBlocks(_ text: String, preferredLinesPerBlock: Int = 16, maximumLinesPerBlock: Int = 64) -> [String] {
        guard !text.isEmpty else { return [] }
        let preferred = max(1, preferredLinesPerBlock)
        let maximum = max(preferred, maximumLinesPerBlock)
        var blocks: [String] = []
        var current: [String] = []
        // Split on the "\n" byte rather than on Characters, where "\r\n" is one grapheme; a "\r" stays on its
        // line and the join restores the "\n".
        for bytes in text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            let line = String(Substring(bytes))
            current.append(line)
            let paragraphEnded = line.allSatisfy(\.isWhitespace) && current.count >= preferred
            if paragraphEnded || current.count >= maximum {
                blocks.append(current.joined(separator: "\n"))
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            blocks.append(current.joined(separator: "\n"))
        }
        return blocks
    }

    /// Splits licence prose into display paragraphs: blank lines separate paragraphs and the hard wraps inside
    /// one are joined with a space, so the text reflows at any width and text size. Leading and trailing
    /// whitespace of each line goes; no word is added, removed or reordered.
    public static func paragraphs(_ text: String) -> [String] {
        var paragraphs: [String] = []
        var lines: [String] = []
        // Split on the "\n" byte as textBlocks does; trimming takes a "\r" with the other whitespace.
        for bytes in text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            let line = String(Substring(bytes)).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty {
                if !lines.isEmpty { paragraphs.append(lines.joined(separator: " ")) }
                lines.removeAll(keepingCapacity: true)
            } else {
                lines.append(line)
            }
        }
        if !lines.isEmpty { paragraphs.append(lines.joined(separator: " ")) }
        return paragraphs
    }

    /// Loads and splits a document off the main actor, for the reader pages.
    public static func loadTextInBackground(
        _ document: ThirdPartyLegalDocument, style: ThirdPartyLegalTextStyle, bundle: Bundle? = nil
    ) async -> ThirdPartyLegalTextLoadResult {
        await Task.detached(priority: .userInitiated) { () -> ThirdPartyLegalTextLoadResult in
            switch load(document, bundle: bundle) {
            case let .unavailable(message): .unavailable(message)
            case let .content(text): .content(style == .prose ? paragraphs(text) : textBlocks(text))
            }
        }.value
    }

    /// `loadSoftwareInventory` off the main actor, for the components page.
    public static func loadSoftwareInventoryInBackground(bundle: Bundle? = nil) async -> ThirdPartySoftwareInventoryLoadResult {
        await Task.detached(priority: .userInitiated) { loadSoftwareInventory(bundle: bundle) }.value
    }

    /// The bundled component inventory, alphabetical by name.
    public static func loadSoftwareInventory(bundle: Bundle? = nil) -> ThirdPartySoftwareInventoryLoadResult {
        switch load(.sbom, bundle: bundle) {
        case let .unavailable(message):
            return .unavailable(message)
        case let .content(text):
            struct Inventory: Decodable { let components: [ThirdPartySoftwareComponent] }
            guard let inventory = try? JSONDecoder().decode(Inventory.self, from: Data(text.utf8)) else {
                return .unavailable(ThirdPartyLegalDocument.sbom.unreadableMessage)
            }
            return .content(inventory.components.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            })
        }
    }

    /// The licence families present, for the filter chips, alphabetical.
    public static func licenceFamilies(in components: [ThirdPartySoftwareComponent]) -> [String] {
        Set(components.flatMap(\.licenceFamilies)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Components matching the search text (name or licence, case and diacritic insensitive) and, when given,
    /// one licence family. Order is kept.
    public static func filter(
        _ components: [ThirdPartySoftwareComponent], search: String, family: String?
    ) -> [ThirdPartySoftwareComponent] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return components.filter { component in
            if let family, !component.licenceFamilies.contains(family) { return false }
            guard !query.isEmpty else { return true }
            return component.name.localizedStandardContains(query) || component.licenceName.localizedStandardContains(query)
        }
    }
}

/// Trackex's own licence facts and published destinations: the Licences intro card and the About rows.
/// The copyright line matches LICENSE and NOTICE; the pages are listed in docs/legal/app-store-urls.md.
public enum TrackexLegal {
    public static let licenceTitle = "GNU Affero General Public License, version 3 only."
    public static let spdx = "AGPL-3.0-only"
    public static let copyrightLine = "\u{00A9} 2026 Magrathean UK Ltd"
    public static let privacyURL = url("https://magrathean.uk/solutions/trackex/app/privacy/")
    public static let supportURL = url("https://magrathean.uk/solutions/trackex/app/support/")
    /// NOTICE, "Source code": until a public repository holds the app's source, it is offered on request from
    /// the support address. Point this at the public repository once it exists.
    public static let sourceCodeURL = url("mailto:contact+trackex@magrathean.uk?subject=Trackex%20source%20code")

    private static func url(_ string: String) -> URL {
        guard let url = URL(string: string) else { preconditionFailure("not a URL: \(string)") }
        return url
    }
}

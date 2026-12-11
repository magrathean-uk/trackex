// Settings > Licences > Notices: the reader's blocks and the generated third-party notices shaped into them.
import Foundation
import TrackexUI

/// A bundled text on a reader page and how it is shown.
struct LegalTextPart: Hashable, Sendable {
    enum Style: Hashable, Sendable {
        /// Licence prose reflowed into paragraphs (`ThirdPartyLegalDocuments.paragraphs`).
        case prose
        /// The file exactly as written, in monospace (`ThirdPartyLegalDocuments.textBlocks`).
        case exact
        /// The generated third-party notices, as headings, rows and licence texts (`ThirdPartyNoticesFormat`).
        case notices
    }

    let document: ThirdPartyLegalDocument
    let style: Style
}

/// A block of a legal text as the reader shows it.
enum LegalBlock: Hashable, Sendable {
    /// The part's title, a header.
    case title(String)
    /// A section heading, a header.
    case heading(String)
    /// Body text: an introduction or a component row.
    case text(String)
    /// A paragraph of licence prose.
    case prose(String)
    /// Verbatim text in monospace: NOTICE and the licence texts.
    case exact(String)
}

enum LegalTextLoadResult: Equatable, Sendable {
    case content([LegalBlock])
    case unavailable(String)
}

/// Reads a part off the main actor and shapes it into blocks.
enum LegalTextReader {
    static func load(_ part: LegalTextPart, bundle: Bundle? = nil) async -> LegalTextLoadResult {
        switch part.style {
        case .prose, .exact:
            let prose = part.style == .prose
            switch await ThirdPartyLegalDocuments.loadTextInBackground(part.document, style: prose ? .prose : .exact, bundle: bundle) {
            case let .content(blocks): return .content(blocks.map(prose ? LegalBlock.prose : LegalBlock.exact))
            case let .unavailable(message): return .unavailable(message)
            }
        case .notices:
            return await Task.detached(priority: .userInitiated) { () -> LegalTextLoadResult in
                switch ThirdPartyLegalDocuments.load(part.document, bundle: bundle) {
                case let .unavailable(message): .unavailable(message)
                case let .content(text): .content(ThirdPartyNoticesFormat.displayBlocks(text))
                }
            }.value
        }
    }
}

/// The generated ThirdPartyNotices.md (scripts/generate-third-party-legal.py, `render_notices`) as the reader shows
/// it: a title and a one-line introduction, the Components heading over a row per package ("GRDB.swift 7.9.0, MIT"),
/// then a "<Package> licence" heading over each licence text, verbatim. Markdown syntax, the generator line and the
/// text hashes stay in the file; no package and no licence text is left out. A file outside this format is shown
/// exactly as written instead, so nothing is ever dropped.
enum ThirdPartyNoticesFormat {
    static let title = "Third-party notices"
    static let introduction = "Open-source packages in the iPhone and Watch apps, with their licence texts."

    /// The reader blocks, or the file's exact text when it does not parse.
    static func displayBlocks(_ markdown: String) -> [LegalBlock] {
        blocks(markdown) ?? ThirdPartyLegalDocuments.textBlocks(markdown).map(LegalBlock.exact)
    }

    /// The reader blocks; nil when the file is not in the generator's format.
    static func blocks(_ markdown: String) -> [LegalBlock]? {
        var lines = Lines(markdown)
        guard lines.all.first?.hasPrefix("# ") == true, let components = lines.all.firstIndex(of: "## Components") else {
            return nil
        }
        lines.index = components + 1
        var blocks: [LegalBlock] = [.title(title), .text(introduction), .heading("Components")]
        var rows = 0
        var texts = 0
        while let line = lines.next() {
            if line.hasPrefix("- ") {
                guard texts == 0, let row = componentRow(line) else { return nil }
                blocks.append(.text(row))
                rows += 1
            } else if line == "## Licence texts" {
                guard rows > 0, texts == 0 else { return nil }
            } else if line.hasPrefix("### Text ") {
                guard let used = lines.next(), let heading = licenceHeading(used), let text = lines.fencedText() else {
                    return nil
                }
                blocks.append(.heading(heading))
                blocks += ThirdPartyLegalDocuments.textBlocks(text).map(LegalBlock.exact)
                texts += 1
            } else {
                return nil
            }
        }
        return rows > 0 && texts > 0 ? blocks : nil
    }

    /// The file's lines, split on the "\n" byte as `ThirdPartyLegalDocuments.textBlocks` does, read in order.
    private struct Lines {
        let all: [String]
        var index = 0

        init(_ text: String) {
            all = text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { String(Substring($0)) }
        }

        /// The next non-empty line.
        mutating func next() -> String? {
            while index < all.count {
                let line = all[index]
                index += 1
                if !line.isEmpty { return line }
            }
            return nil
        }

        /// A fenced licence text ("```text" ... "```", the fence longer than any backtick run inside), exactly as
        /// written; nil when the fence is missing, never closes or holds nothing.
        mutating func fencedText() -> String? {
            guard let open = next(), open.hasSuffix("text") else { return nil }
            let fence = String(open.dropLast(4))
            guard fence.count >= 3, fence.allSatisfy({ $0 == "`" }), let close = all[index...].firstIndex(of: fence),
                  close > index else { return nil }
            defer { index = close + 1 }
            return all[index..<close].joined(separator: "\n")
        }
    }

    /// "- GRDB.swift 7.9.0: MIT, https://github.com/groue/GRDB.swift. Licence files: LICENSE (text 9853f9dce813)."
    /// becomes "GRDB.swift 7.9.0, MIT".
    static func componentRow(_ line: String) -> String? {
        let item = line.dropFirst(2)
        guard let colon = item.range(of: ": "),
              let files = item.range(of: ". Licence files: ", options: .backwards),
              colon.upperBound <= files.lowerBound else { return nil }
        let package = item[..<colon.lowerBound]
        var licence = item[colon.upperBound..<files.lowerBound]
        if let comma = licence.range(of: ", ", options: .backwards), licence[comma.upperBound...].contains("://") {
            licence = licence[..<comma.lowerBound]
        }
        guard !package.isEmpty, !licence.isEmpty else { return nil }
        return "\(package), \(licence)"
    }

    /// "SHA-256 <hash>. Used by: CoreGPX 0.9.4." becomes "CoreGPX licence"; several packages are named together,
    /// "A, B and C licence".
    static func licenceHeading(_ line: String) -> String? {
        guard line.hasPrefix("SHA-256 "), line.hasSuffix("."), let used = line.range(of: ". Used by: ") else { return nil }
        var names: [String] = []
        for user in line[used.upperBound...].dropLast().components(separatedBy: ", ") {
            let words = user.split(separator: " ")
            guard words.count >= 2 else { return nil }
            let name = words.dropLast().joined(separator: " ")
            if !names.contains(name) { names.append(name) }
        }
        guard let last = names.last else { return nil }
        let named = names.count == 1 ? last : names.dropLast().joined(separator: ", ") + " and " + last
        return "\(named) licence"
    }
}

import Foundation

/// CoreGPX matches literal element names, so a file whose GPX elements carry a namespace prefix
/// (`<g:gpx xmlns:g="http://www.topografix.com/GPX/1/1">`) would read as having no tracks. Such a file, and no other, is
/// rewritten once, namespace-aware, with every GPX element under the default namespace and every other
/// element, attribute and prefix declaration kept as it was, so CoreGPX and the raw pass read it like the
/// equivalent unprefixed file.
enum GPXNamespace {
    static let uris: Set<String> = ["http://www.topografix.com/GPX/1/1", "http://www.topografix.com/GPX/1/0"]

    /// Room for the rewrite of the largest file accepted; an ordinary one stays about its own size.
    static let maximumBytes = GPXImporter.maximumFileBytes + 5_000_000
    /// Real namespace names are short. The rewrite may repeat one on every element.
    static let maximumURIBytes = 1_000

    /// The file with its GPX elements unprefixed, or nil when no GPX element needs rewriting or the file
    /// is not well-formed. Throws `namespacesTooLarge` as soon as a rewrite that is needed passes `limit` bytes,
    /// or on a namespace name over `maximumURIBytes`.
    static func unprefixed(_ data: Data, limit: Int = maximumBytes) throws -> Data? {
        guard mayPrefixGPX(data) else { return nil }
        let writer = Writer(limit: limit)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.delegate = writer
        let parsed = parser.parse()
        guard !writer.tooLarge else { throw GPXImportError.namespacesTooLarge }
        guard parsed, writer.rewrites else { return nil }
        return Data(writer.out.utf8)
    }

    /// Whether a prefix may be bound to a GPX namespace, from the bytes alone. Most files declare prefixes for other
    /// namespaces only (`xsi`, a vendor's, Trackex's own): none of their elements needs rewriting, so no second
    /// document is built for them. Every declaration is looked at, not only the root's. When in doubt the answer is
    /// yes: a name written with a character reference, one over `maximumURIBytes`, which the rewrite refuses, and a
    /// zero byte at the start, which may mean UTF-16 or UTF-32.
    static func mayPrefixGPX(_ data: Data) -> Bool {
        guard !data.prefix(4).contains(0) else { return true }
        let declaration = Data("xmlns:".utf8)
        let quotes: Set<UInt8> = [UInt8(ascii: "\""), UInt8(ascii: "'")]
        // Room for the prefix and the spaces around the equals sign.
        let longestPrefix = 1_000
        var from = data.startIndex
        while let found = data.range(of: declaration, in: from..<data.endIndex) {
            from = found.upperBound
            guard let open = data[from...].prefix(longestPrefix).firstIndex(where: quotes.contains) else { return true }
            let value = data[(open + 1)...].prefix(maximumURIBytes + 1)
            guard let close = value.firstIndex(of: data[open]) else { return true }
            let name = String(bytes: data[(open + 1)..<close], encoding: .utf8) ?? "&"
            if name.contains("&") || uris.contains(name) { return true }
        }
        return false
    }

    private final class Writer: NSObject, XMLParserDelegate {
        var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        /// Whether any GPX element needed rewriting.
        var rewrites = false
        private(set) var tooLarge = false
        /// The output passed `limit` and was dropped. Refused only if an element needs rewriting, before or after.
        private var overLimit = false
        private let limit: Int
        private var started = false
        private var pending: [(prefix: String, uri: String)] = []
        private var defaultNamespaces: [String] = []

        init(limit: Int) { self.limit = limit }

        private func stop(_ parser: XMLParser) {
            tooLarge = true
            parser.abortParsing()
        }

        private func write(_ text: String, _ parser: XMLParser) {
            guard !tooLarge, !overLimit else { return }
            out += text
            guard out.utf8.count > limit else { return }
            overLimit = true
            out = ""
            if rewrites { stop(parser) }
        }

        func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
            guard namespaceURI.utf8.count <= GPXNamespace.maximumURIBytes else {
                stop(parser)
                return
            }
            pending.append((prefix, namespaceURI))
        }

        func parser(
            _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            let qName = qualifiedName ?? name
            let isGPX = GPXNamespace.uris.contains(namespaceURI ?? "")
            let outputName = isGPX ? name : qName
            var tag = "<" + outputName
            if !started {
                started = true
                guard isGPX, name == "gpx" else {
                    parser.abortParsing()
                    return
                }
            }
            if isGPX && qName != name {
                rewrites = true
                guard !overLimit else {
                    stop(parser)
                    return
                }
            }
            let inherited = defaultNamespaces.last ?? ""
            let desired = outputName.contains(":") ? inherited : (namespaceURI ?? "")
            if desired != inherited { tag += " xmlns=\"\(GPXExporter.escape(desired))\"" }
            defaultNamespaces.append(desired)
            for (prefix, uri) in pending where !prefix.isEmpty {
                tag += " xmlns:\(prefix)=\"\(GPXExporter.escape(uri))\""
            }
            pending = []
            for (key, value) in attributes.sorted(by: { $0.key < $1.key }) {
                tag += " \(key)=\"\(GPXExporter.escape(value))\""
            }
            write(tag + ">", parser)
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard !tooLarge else { return }
            write("</" + (GPXNamespace.uris.contains(namespaceURI ?? "") ? name : qualifiedName ?? name) + ">", parser)
            defaultNamespaces.removeLast()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            write(GPXExporter.escape(string), parser)
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            write(GPXExporter.escape(String(bytes: CDATABlock, encoding: .utf8) ?? ""), parser)
        }
    }
}

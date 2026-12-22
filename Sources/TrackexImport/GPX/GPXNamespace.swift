import Foundation

/// CoreGPX matches literal element names, so a file whose GPX elements carry a namespace prefix
/// (`<g:gpx xmlns:g="http://www.topografix.com/GPX/1/1">`) would read as having no tracks. Such a file is
/// rewritten once, namespace-aware, with every GPX element under the default namespace and every other
/// element, attribute and prefix declaration kept as it was, so CoreGPX and the raw pass read it like the
/// equivalent unprefixed file.
enum GPXNamespace {
    static let uris: Set<String> = ["http://www.topografix.com/GPX/1/1", "http://www.topografix.com/GPX/1/0"]

    /// The file with its GPX elements unprefixed, or nil when no GPX element needs rewriting or the file
    /// is not well-formed.
    static func unprefixed(_ data: Data) -> Data? {
        // Do not build a second XML document for files without namespace prefixes.
        // A zero byte may indicate UTF-16 or UTF-32, which need the XML parser.
        guard data.prefix(4).contains(0) || data.range(of: Data("xmlns:".utf8)) != nil else { return nil }
        let writer = Writer()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.delegate = writer
        guard parser.parse(), writer.rewrites else { return nil }
        return Data(writer.out.utf8)
    }

    private final class Writer: NSObject, XMLParserDelegate {
        var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        /// Whether any GPX element needed rewriting.
        var rewrites = false
        private var started = false
        private var pending: [(prefix: String, uri: String)] = []
        private var defaultNamespaces: [String] = []

        func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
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
            if isGPX && qName != name { rewrites = true }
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
            out += tag + ">"
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            out += "</" + (GPXNamespace.uris.contains(namespaceURI ?? "") ? name : qualifiedName ?? name) + ">"
            defaultNamespaces.removeLast()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            out += GPXExporter.escape(string)
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            out += GPXExporter.escape(String(bytes: CDATABlock, encoding: .utf8) ?? "")
        }
    }
}

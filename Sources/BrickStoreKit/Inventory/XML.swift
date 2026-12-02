import Foundation

extension BrickLink {
    /// A minimal XML element tree (Foundation's `XMLDocument` is macOS-only).
    public struct XMLElementNode: Hashable, Sendable {
        public enum Child: Hashable, Sendable {
            case element(XMLElementNode)
            case text(String)
            case cdata(String)
        }

        public var name: String
        /// In document order where known. `XMLParser` reports attributes as a dictionary, so parsed
        /// attributes are sorted by name except for the ones in `XMLReader.attributeOrder`.
        public var attributes: [(name: String, value: String)]
        public var children: [Child]

        public init(name: String, attributes: [(name: String, value: String)] = [], children: [Child] = []) {
            self.name = name
            self.attributes = attributes
            self.children = children
        }

        public subscript(attribute name: String) -> String? {
            attributes.first { $0.name == name }?.value
        }

        public var elements: [XMLElementNode] {
            children.compactMap { if case let .element(e) = $0 { e } else { nil } }
        }

        /// Concatenated text and CDATA content (`QXmlStreamReader::readElementText`).
        public var text: String {
            children.reduce(into: "") { s, c in
                switch c {
                case let .text(t), let .cdata(t): s += t
                case .element: break
                }
            }
        }

        public static func == (a: Self, b: Self) -> Bool {
            a.name == b.name && a.children == b.children
                && a.attributes.map(\.name) == b.attributes.map(\.name) && a.attributes.map(\.value) == b.attributes.map(\.value)
        }

        public func hash(into h: inout Hasher) {
            h.combine(name)
            for a in attributes { h.combine(a.name); h.combine(a.value) }
            h.combine(children)
        }
    }

    public struct XMLError: Error, CustomStringConvertible {
        public var message: String
        public var line: Int
        public var column: Int
        public var description: String { "XML parse error at line \(line), column \(column): \(message)" }
    }
}

/// Parses a whole document into an `XMLElementNode` tree.
enum XMLReader {
    /// Attribute names to keep in this order (the rest are sorted), so re-written files match.
    static let attributeOrder = ["Application", "Version", "Currency", "BrickLinkChangelogId", "Compressed"]

    static func parse(_ data: Data) throws -> BrickLink.XMLElementNode {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        let ok = parser.parse()
        // Like BrickStore, ignore trailing garbage once the root element is complete.
        if let root = delegate.root, delegate.stack.isEmpty { return root }
        if let error = delegate.error { throw error }
        let message = ok ? "Premature end of document" : parser.parserError.map { ($0 as NSError).localizedDescription } ?? "Unknown error"
        throw BrickLink.XMLError(message: message, line: parser.lineNumber, column: parser.columnNumber)
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var stack: [BrickLink.XMLElementNode] = []
        var root: BrickLink.XMLElementNode?
        var error: BrickLink.XMLError?

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            guard root == nil else { return parser.abortParsing() } // trailing garbage
            let ordered = attributes.sorted { a, b in
                let ia = XMLReader.attributeOrder.firstIndex(of: a.key) ?? .max
                let ib = XMLReader.attributeOrder.firstIndex(of: b.key) ?? .max
                return ia != ib ? ia < ib : a.key < b.key
            }
            stack.append(.init(name: name, attributes: ordered.map { ($0.key, $0.value) }))
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard let node = stack.popLast() else { return }
            if stack.isEmpty {
                root = node
                parser.abortParsing()
            } else {
                stack[stack.count - 1].children.append(.element(node))
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard !stack.isEmpty else { return }
            if case let .text(t) = stack[stack.count - 1].children.last {
                stack[stack.count - 1].children[stack[stack.count - 1].children.count - 1] = .text(t + string)
            } else {
                stack[stack.count - 1].children.append(.text(string))
            }
        }

        func parser(_ parser: XMLParser, foundCDATA block: Data) {
            guard !stack.isEmpty else { return }
            stack[stack.count - 1].children.append(.cdata(String(decoding: block, as: UTF8.self)))
        }
    }
}

/// Writes XML exactly like `QXmlStreamWriter`, so files match the desktop app byte for byte.
/// With `indent`, it auto-formats the way BrickStore's `.bsx` writer does (`setAutoFormattingIndent(1)`).
struct XMLWriter {
    private(set) var output = ""
    private let indent: String?
    private var openElements: [(name: String, hasChildElements: Bool)] = []
    private var startTagOpen = false
    private var lastWasText = false

    init(indent: Int? = nil) {
        self.indent = indent.map { String(repeating: " ", count: $0) }
    }

    mutating func startDocument() {
        output += "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
    }

    mutating func endDocument() {
        while !openElements.isEmpty { endElement() }
        if indent != nil { output += "\n" }
    }

    mutating func startElement(_ name: String, attributes: [(name: String, value: String)] = []) {
        closeStartTag()
        if !openElements.isEmpty { openElements[openElements.count - 1].hasChildElements = true }
        newlineAndIndent(depth: openElements.count)
        output += "<" + name
        openElements.append((name, false))
        startTagOpen = true
        for a in attributes { writeAttribute(a.name, a.value) }
        lastWasText = false
    }

    mutating func writeAttribute(_ name: String, _ value: String) {
        precondition(startTagOpen, "attributes must follow startElement")
        output += " \(name)=\"\(Self.escape(value, attribute: true))\""
    }

    mutating func endElement() {
        guard let element = openElements.popLast() else { return }
        if startTagOpen {
            output += "/>"
            startTagOpen = false
        } else {
            if element.hasChildElements && !lastWasText { newlineAndIndent(depth: openElements.count) }
            output += "</\(element.name)>"
        }
        lastWasText = false
    }

    mutating func emptyElement(_ name: String, attributes: [(name: String, value: String)] = []) {
        startElement(name, attributes: attributes)
        endElement()
    }

    mutating func textElement(_ name: String, _ text: String) {
        startElement(name)
        characters(text)
        endElement()
    }

    mutating func characters(_ text: String) {
        closeStartTag()
        output += Self.escape(text, attribute: false)
        if !text.isEmpty { lastWasText = true }
    }

    mutating func cdata(_ text: String) {
        closeStartTag()
        output += "<![CDATA[" + text.replacing("]]>", with: "]]]]><![CDATA[>") + "]]>"
        lastWasText = true
    }

    /// Re-emits a parsed element, dropping whitespace-only text between child elements.
    mutating func write(_ node: BrickLink.XMLElementNode) {
        startElement(node.name, attributes: node.attributes)
        let hasElements = !node.elements.isEmpty
        for child in node.children {
            switch child {
            case let .element(e): write(e)
            case let .text(t): if !(hasElements && t.allSatisfy(\.isWhitespace)) { characters(t) }
            case let .cdata(t): cdata(t)
            }
        }
        endElement()
    }

    private mutating func closeStartTag() {
        if startTagOpen {
            output += ">"
            startTagOpen = false
        }
    }

    private mutating func newlineAndIndent(depth: Int) {
        guard let indent, !output.isEmpty, !lastWasText else { return }
        output += "\n" + String(repeating: indent, count: depth)
    }

    /// `QXmlStreamWriterPrivate::writeEscaped`: `<>&"` always, tab/CR/LF only in attributes.
    static func escape(_ s: String, attribute: Bool) -> String {
        guard s.unicodeScalars.contains(where: { "<>&\"\t\r\n".unicodeScalars.contains($0) }) else { return s }
        var out = ""
        out.unicodeScalars.reserveCapacity(s.unicodeScalars.count + 16)
        for u in s.unicodeScalars {
            switch u {
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "&": out += "&amp;"
            case "\"": out += "&quot;"
            case "\t" where attribute: out += "&#9;"
            case "\r" where attribute: out += "&#13;"
            case "\n" where attribute: out += "&#10;"
            default: out.unicodeScalars.append(u)
            }
        }
        return out
    }
}

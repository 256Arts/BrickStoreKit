import Foundation
import UniformTypeIdentifiers

extension BrickLink {
    /// The files BrickStore opens: its own `.bsx`, BrickLink XML, and CSV/TSV spreadsheets.
    public enum ImportFormat: Sendable, Equatable {
        case bsx
        case brickLinkXML
        /// CSV/TSV: needs a column mapping (`CSVImport`).
        case delimitedText

        /// For file importers and drops.
        public static let contentTypes: [UTType] = [.bsx, .xml, .commaSeparatedText, .tabSeparatedText, .delimitedText, .plainText]

        /// The format of a file, from its extension; `nil` if BrickStore can't read it.
        public init?(url: URL) {
            if url.pathExtension.lowercased() == "bsx" {
                self = .bsx
                return
            }
            guard let type = UTType(filenameExtension: url.pathExtension) else { return nil }
            if type.conforms(to: .xml) {
                self = .brickLinkXML
            } else if type.conforms(to: .delimitedText) || type.conforms(to: .plainText) {
                self = .delimitedText
            } else {
                return nil
            }
        }

        /// The format of pasted text: XML if it looks like markup, otherwise rows from a spreadsheet.
        public init(text: String) {
            let head = text.drop { $0.isWhitespace }.prefix(512)
            if head.hasPrefix("<") {
                self = head.contains("<BrickStoreXML") || head.contains("<BrickStockXML") ? .bsx : .brickLinkXML
            } else {
                self = .delimitedText
            }
        }
    }

    /// Reads the lots of a file. CSV/TSV columns are guessed from the header; to let the user map
    /// them, use `CSVImport` instead.
    public static func importInventory(_ data: Data, format: ImportFormat, database: Database?) throws -> XMLImport {
        switch format {
        case .bsx:
            var report = ParseReport()
            let inventory = try Inventory(bsx: data, database: database, report: &report)
            return XMLImport(lots: inventory.lots, currencyCode: inventory.currencyCode, report: report, purpose: inventory.purpose)
        case .brickLinkXML:
            return try importXML(data, database: database)
        case .delimitedText:
            let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) ?? String(decoding: data, as: UTF8.self)
            let line = text.prefix { !$0.isNewline }
            let delimiter = line.contains("\t") ? Character("\t") : line.contains(";") && !line.contains(",") ? ";" : ","
            let (inventory, report) = CSVImport.inventory(from: data, delimiter: delimiter, database: database)
            return XMLImport(lots: inventory.lots, currencyCode: inventory.currencyCode, report: report, purpose: inventory.inferredPurpose)
        }
    }
}

// MARK: - CSV export

extension BrickLink.Inventory {
    /// The lots as CSV, with headers `CSVImport.guessMapping` recognizes, so an export opens again unchanged.
    public func csv() -> String {
        var lines = ["Item Type,Item Id,Description,Color Id,Color Name,Condition,Quantity,Price,Cost,Bulk,Sale,Comments,Remarks"]
        for lot in lots {
            let fields: [String] = [
                lot.itemTypeID.map(String.init) ?? "", lot.itemID, lot.itemName, String(lot.colorID), lot.colorName,
                lot.condition == .new ? "N" : "U", String(lot.quantity), Self.number(lot.price), Self.number(lot.cost),
                String(lot.bulkQuantity), String(lot.sale), lot.comments, lot.remarks,
            ]
            lines.append(fields.map(Self.quoted).joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func number(_ value: Double) -> String { String(format: "%.3f", finite(value)) }

    private static func quoted(_ field: String) -> String {
        guard field.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return field }
        return "\"" + field.replacing("\"", with: "\"\"") + "\""
    }
}

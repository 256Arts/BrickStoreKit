import BrickCore
import Foundation

/// BrickStore's prebuilt `database-v12` catalog file (BSDB chunks), read only to convert it into a BrickKit
/// catalog (`BrickLink.Catalog`) — the app never queries it directly.
///
/// The file is memory-mapped: colors, categories, item types, changelogs and relationships are decoded up
/// front, items are indexed (offset of their id, name and arrays) and decoded one by one while converting.
final class BrickStoreDatabase {
    enum Error: Swift.Error, CustomStringConvertible {
        case wrongMagic
        case unsupportedVersion(UInt32)
        case corrupt(String)
        case missingChunks([String])
        case checksumMismatch
        case download(String)

        var description: String {
            switch self {
            case .wrongMagic: "Invalid database format (wrong magic)"
            case let .unsupportedVersion(v): "Invalid database version: expected \(BrickStoreDatabase.version), got \(v)"
            case let .corrupt(why): "Corrupt database: \(why)"
            case let .missingChunks(c): "Not all required data chunks were found: missing \(c.joined(separator: ", "))"
            case .checksumMismatch: "Checksum mismatch after decompression"
            case let .download(why): "Database download failed: \(why)"
            }
        }
    }

    static let version: UInt32 = 12
    static let fileName = "database-v\(version)"

    let generationDate: Date
    let colors: [BrickLink.Color]
    let ldrawExtraColors: [BrickLink.Color]
    let categories: [BrickLink.Category]
    let itemTypes: [BrickLink.ItemType]
    let itemChangelog: [BrickLink.ItemChangeLogEntry]
    let colorChangelog: [BrickLink.ColorChangeLogEntry]
    let latestChangelogID: UInt32
    let relationships: [BrickLink.Relationship]
    let relationshipMatches: [BrickLink.CatalogRelationshipMatch]
    /// BrickLink API credentials shipped with the database, keyed by id (`affiliate`).
    let apiKeys: [String: String]
    let apiQuirks: Set<APIQuirk>

    let file: MappedFile
    let itemRecords: ContiguousArray<ItemRecord>

    /// Per-item index into the mapped file.
    struct ItemRecord {
        var idOffset: UInt32     // length prefix of the id; the name follows it
        var arraysOffset: UInt32 // length prefix of appears-in; the other arrays follow it
        var weight: Float
        var defaultColorIndex: UInt16 // 0xfff = none
        var itemTypeIndex: UInt8      // 0xf = none
        var yearFrom: UInt8
        var yearTo: UInt8
    }

    /// On-disk order and element sizes of an item's arrays after its fixed fields.
    enum Field: Int, CaseIterable {
        case appearsIn, consistsOf, knownColors, categories, relationshipMatchIDs, dimensions, pccs, alternateIDs
        static let elementSizes = [4, 8, 2, 2, 2, 8, 8, 1]
    }

    /// Reads (and validates the structure of) a decompressed database file.
    init(contentsOf url: URL) throws {
        let file = try MappedFile(url: url)
        file.advise(MADV_SEQUENTIAL)
        var r = ByteReader(file: file, position: 0, limit: file.count)

        guard try r.read(UInt32.self) == chunkID("BSDB") else { throw Error.wrongMagic }
        let version = try r.read(UInt32.self)
        guard version == Self.version else { throw Error.unsupportedVersion(version) }
        let rootSize = Int(try r.read(UInt64.self))
        let rootEnd = r.position + rootSize
        guard rootSize >= 0, rootEnd <= file.count else { throw Error.corrupt("root chunk size") }

        var generationDate: Date?
        var colors: [BrickLink.Color]?, ldrawExtraColors: [BrickLink.Color] = []
        var categories: [BrickLink.Category]?, itemTypes: [BrickLink.ItemType]?
        var items: ContiguousArray<ItemRecord>?
        var changelog: (UInt32, [BrickLink.ItemChangeLogEntry], [BrickLink.ColorChangeLogEntry])?
        var relationships: [BrickLink.Relationship]?, matches: [BrickLink.CatalogRelationshipMatch]?
        var apiKeys: [String: String]?, quirks: Set<APIQuirk>?

        func count(_ max: Int) throws -> Int {
            let c = Int(try r.read(UInt32.self))
            guard c <= max else { throw Error.corrupt("count \(c) exceeds maximum \(max) at \(r.position - 4)") }
            return c
        }

        while r.position < rootEnd {
            let id = try r.read(UInt32.self), version = try r.read(UInt32.self)
            let size = Int(try r.read(UInt64.self))
            let start = r.position
            guard size >= 0, start + size <= rootEnd else { throw Error.corrupt("chunk size at \(start - 16)") }
            r.limit = start + size

            switch (id, version) {
            case (chunkID("DATE"), 1):
                generationDate = try Self.readDateTime(&r)
            case (chunkID("COL "), 1):
                colors = try (0 ..< count(1_000)).map { try Self.readColor(&r, index: $0) }
            case (chunkID("LCOL"), 1):
                ldrawExtraColors = try (0 ..< count(1_000)).map { try Self.readColor(&r, index: $0) }
            case (chunkID("CAT "), 1):
                categories = try (0 ..< count(10_000)).map { try Self.readCategory(&r, index: $0) }
            case (chunkID("TYPE"), 1):
                itemTypes = try (0 ..< count(20)).map { try Self.readItemType(&r, index: $0) }
            case (chunkID("ITEM"), 1):
                let n = try count(1_000_000)
                var records = ContiguousArray<ItemRecord>()
                records.reserveCapacity(n)
                for _ in 0 ..< n { records.append(try Self.readItem(&r)) }
                items = records
            case (chunkID("CHGL"), 2):
                let latest = try r.read(UInt32.self)
                let ic = try count(1_000_000), cc = try count(1_000)
                let itemLog = try (0 ..< ic).map { _ in
                    BrickLink.ItemChangeLogEntry(id: try r.read(), julianDay: try r.read(),
                                                 fromItemTypeAndID: try r.utf8String(), toItemTypeAndID: try r.utf8String())
                }
                let colorLog = try (0 ..< cc).map { _ in
                    BrickLink.ColorChangeLogEntry(id: try r.read(), julianDay: try r.read(), fromColorID: try r.read(), toColorID: try r.read())
                }
                changelog = (latest, itemLog, colorLog)
            case (chunkID("REL "), 1):
                relationships = try (0 ..< count(1_000)).map { _ in
                    BrickLink.Relationship(id: try r.read(), name: try r.utf16String(), count: try r.read())
                }
            case (chunkID("RELM"), 1):
                matches = try (0 ..< count(1_000_000)).map { _ in
                    let id: UInt32 = try r.read(), rel: UInt32 = try r.read()
                    let (offset, n) = try r.skipArray(elementSize: 4)
                    return BrickLink.CatalogRelationshipMatch(id: id, relationshipID: rel,
                                                              itemIndexes: (0 ..< n).map { Int(file.load(offset + 4 + $0 * 4, as: UInt32.self)) })
                }
            case (chunkID("AKEY"), 1):
                var keys: [String: String] = [:]
                for _ in 0 ..< (try count(100)) {
                    let id = Self.unscramble(try r.bytes()), key = Self.unscramble(try r.bytes())
                    keys[String(decoding: id, as: UTF8.self)] = String(decoding: key, as: UTF8.self)
                }
                apiKeys = keys
            case (chunkID("QIRK"), 1):
                quirks = Set(try (0 ..< count(100)).compactMap { _ in APIQuirk(rawValue: try r.read()) })
            default:
                break // unknown chunks are skipped, like BrickStore
            }

            // BrickStore seeks to the chunk end if a reader stopped short; overruns are caught by `limit`.
            r.limit = rootEnd
            r.position = start + size
            try r.skip((16 - size % 16) % 16)
            guard try r.read(UInt64.self) == UInt64(size), try r.read(UInt32.self) == version, try r.read(UInt32.self) == id else {
                throw Error.corrupt("chunk trailer mismatch at \(r.position - 16)")
            }
        }

        guard let colors, let categories, let itemTypes, let items, let changelog, let relationships,
              let matches, let apiKeys else {
            let missing: [(String, Bool)] = [("COL ", colors == nil), ("CAT ", categories == nil), ("TYPE", itemTypes == nil),
                                             ("ITEM", items == nil), ("CHGL", changelog == nil), ("REL ", relationships == nil),
                                             ("RELM", matches == nil), ("AKEY", apiKeys == nil)]
            throw Error.missingChunks(missing.filter(\.1).map(\.0))
        }

        self.file = file
        self.generationDate = generationDate ?? .distantPast
        self.colors = colors
        self.ldrawExtraColors = ldrawExtraColors
        self.categories = categories
        self.itemTypes = itemTypes
        self.itemRecords = items
        (self.latestChangelogID, self.itemChangelog, self.colorChangelog) = changelog
        self.relationships = relationships
        self.relationshipMatches = matches
        self.apiKeys = apiKeys
        self.apiQuirks = quirks ?? Set(APIQuirk.allCases)
        file.advise(MADV_RANDOM)
    }

    // MARK: Conversion

    /// BrickStore's API quirk numbers (`QIRK` chunk).
    enum APIQuirk: UInt32, CaseIterable, Hashable, Sendable {
        case orderQtyHasComma = 1
        case orderXMLHasUnescapedFields
        case inventoryCommentsAreDoubleEscaped
        case inventoryRemarksAreDoubleEscaped
        case passwordLimitedTo15Characters
        case catalogDownloadEntitiesAreDoubleEscaped

        /// The XML-related quirks as BrickKit catalog flags; the others don't concern BrickKit.
        static func workarounds(_ quirks: Set<Self>) -> BrickLink.XMLWorkarounds {
            var result: BrickLink.XMLWorkarounds = []
            if quirks.contains(.orderQtyHasComma) { result.insert(.groupedOrderQuantities) }
            if quirks.contains(.orderXMLHasUnescapedFields) { result.insert(.unescapedOrderText) }
            if quirks.contains(.inventoryCommentsAreDoubleEscaped) { result.insert(.doubleEscapedComments) }
            if quirks.contains(.inventoryRemarksAreDoubleEscaped) { result.insert(.doubleEscapedRemarks) }
            return result
        }
    }

    /// BrickStore's color type bits (solid, transparent, glitter, speckle, metallic, chrome, pearl, milky,
    /// modulex, satin from bit 0) as BrickKit's `ColorType`.
    static func colorType(_ flags: UInt32) -> BrickLink.ColorType {
        let order: [BrickLink.ColorType] = [.solid, .transparent, .glitter, .speckle, .metallic, .chrome, .pearl, .milky, .modulex, .satin]
        return order.indices.reduce(into: []) { type, bit in
            if flags & 1 << bit != 0 { type.insert(order[bit]) }
        }
    }

    /// The same catalog as a BrickKit catalog file. Item, color and category order (and so every index) is kept.
    func catalogWriter() throws -> CatalogWriter {
        var writer = CatalogWriter(generationDate: generationDate)
        writer.latestChangelogID = latestChangelogID
        writer.xmlWorkarounds = APIQuirk.workarounds(apiQuirks)
        writer.colors = colors
        writer.ldrawExtraColors = ldrawExtraColors
        writer.categories = categories
        writer.itemTypes = itemTypes
        writer.itemChangelog = itemChangelog
        writer.colorChangelog = colorChangelog
        writer.relationships = relationships
        writer.relationshipMatches = relationshipMatches
        let colorCount = colors.count, categoryCount = categories.count, itemCount = itemRecords.count
        func check(_ i: Int, _ count: Int, _ what: StaticString) throws {
            guard i < count else { throw Error.corrupt("\(what) index \(i) is out of range (\(count))") }
        }
        for index in itemRecords.indices {
            let item = try self.item(at: index)
            for c in item.categoryIndexes { try check(c, categoryCount, "category") }
            for c in item.knownColorIndexes { try check(c, colorCount, "known-color") }
            for c in item.consistsOf { try check(c.itemIndex, itemCount, "consists-of item"); try check(c.colorIndex, colorCount, "consists-of color") }
            for a in item.appearsIn {
                try check(a.colorIndex, colorCount, "appears-in color")
                for e in a.entries { try check(e.itemIndex, itemCount, "appears-in item") }
            }
            try writer.append(item)
        }
        return writer
    }

    /// Converts a decompressed `database-v12` file into a catalog file at `destination`. Returns the database's API keys.
    @discardableResult
    static func convert(_ source: URL, to destination: URL) throws -> [String: String] {
        let database = try BrickStoreDatabase(contentsOf: source)
        try database.catalogWriter().write(to: destination)
        return database.apiKeys
    }

    func item(at index: Int) throws -> BrickLink.CatalogItem {
        let rec = itemRecords[index]
        func location(_ field: Field) -> (offset: Int, count: Int) {
            var o = Int(rec.arraysOffset)
            for f in 0 ..< field.rawValue {
                let n = file.load(o, as: UInt32.self)
                o += 4 + (n == .max ? 0 : Int(n) * Field.elementSizes[f])
            }
            let n = file.load(o, as: UInt32.self)
            return (o + 4, n == .max ? 0 : Int(n))
        }
        func u16s(_ field: Field) -> [Int] {
            let (o, n) = location(field)
            return (0 ..< n).map { Int(file.load(o + $0 * 2, as: UInt16.self)) }
        }
        func u64s(_ field: Field) -> [UInt64] {
            let (o, n) = location(field)
            return (0 ..< n).map { file.load(o + $0 * 8, as: UInt64.self) }
        }

        let idOffset = Int(rec.idOffset), idLength = file.load(idOffset, as: UInt32.self)
        let nameOffset = idOffset + 4 + (idLength == .max ? 0 : Int(idLength))

        // Appears-in: per color, a header (color | size << 12) followed by `size` entries (quantity | item << 12).
        var appearsIn: [BrickLink.AppearsIn] = []
        let (aOffset, aCount) = location(.appearsIn)
        var i = 0
        while i < aCount {
            let header = file.load(aOffset + i * 4, as: UInt32.self)
            let color = Int(header & 0xfff), size = Int(header >> 12)
            i += 1
            guard size <= aCount - i else { throw Error.corrupt("appears-in record size \(size) exceeds the array") }
            let entries = (i ..< i + size).compactMap { j -> (quantity: Int, itemIndex: Int)? in
                let e = file.load(aOffset + j * 4, as: UInt32.self), quantity = Int(e & 0xfff)
                return quantity == 0 ? nil : (quantity, Int(e >> 12))
            }
            appearsIn.append(BrickLink.AppearsIn(colorIndex: color, entries: entries))
            i += size
        }

        let consistsOf = u64s(.consistsOf).map { v in
            BrickLink.ConsistsOf(quantity: Int(v & 0xfff), itemIndex: Int(v >> 12 & 0xfffff), colorIndex: Int(v >> 32 & 0xfff),
                                 isExtra: v >> 44 & 1 != 0, isAlternate: v >> 45 & 1 != 0, alternateID: Int(v >> 46 & 0x3f),
                                 isCounterPart: v >> 52 & 1 != 0)
        }
        let dimensions: [BrickLink.Dimensions] = {
            let (o, n) = location(.dimensions)
            return (0 ..< n).map { k in
                let p = o + k * 8
                func half(_ d: Int) -> Float { halfToFloat(file.load(p + d, as: UInt16.self)) }
                return BrickLink.Dimensions(x: half(0), y: half(2), z: half(4), offset: Int(file.load(p + 6, as: UInt8.self)),
                                            length: Int(file.load(p + 7, as: UInt8.self)))
            }
        }()
        let pccs = u64s(.pccs).map { v in BrickLink.PCC(code: UInt32(truncatingIfNeeded: v), colorIndex: Int(v >> 32 & 0xfff)) }

        return BrickLink.CatalogItem(
            id: file.utf8String(at: idOffset),
            name: file.utf16String(at: nameOffset),
            itemTypeIndex: rec.itemTypeIndex == 0xf ? nil : Int(rec.itemTypeIndex),
            defaultColorIndex: rec.defaultColorIndex == 0xfff ? nil : Int(rec.defaultColorIndex),
            weight: Double(rec.weight),
            yearReleased: rec.yearFrom == 0 ? nil : Int(rec.yearFrom) + 1900,
            yearLastProduced: rec.yearTo == 0 ? nil : Int(rec.yearTo) + 1900,
            categoryIndexes: u16s(.categories),
            knownColorIndexes: u16s(.knownColors),
            consistsOf: consistsOf,
            appearsIn: appearsIn,
            relationshipMatchIDs: u16s(.relationshipMatchIDs),
            dimensions: dimensions,
            pccs: pccs,
            alternateIDs: file.utf8String(at: location(.alternateIDs).offset - 4))
    }

    // MARK: Chunk readers

    static func readColor(_ r: inout ByteReader, index: Int) throws -> BrickLink.Color {
        let id: UInt32 = try r.read(), name = try r.utf16String(), ldrawID: Int32 = try r.read()
        let rgb = try r.color(), flags: UInt32 = try r.read(), popularity = try r.float()
        let yearFrom: UInt16 = try r.read(), yearTo: UInt16 = try r.read()
        let ldrawColor = try r.color(), ldrawEdgeColor = try r.color(), luminance = try r.float()
        let pMin = try r.float(), pMax = try r.float(), pColor = try r.color()
        let pFraction = try r.float(), pVFraction = try r.float()
        return .init(index: index, id: id, name: name, rgb: rgb, type: Self.colorType(flags), ldrawID: ldrawID,
                     ldrawColor: ldrawColor, ldrawEdgeColor: ldrawEdgeColor, luminance: luminance,
                     particleMinSize: pMin, particleMaxSize: pMax, particleFraction: pFraction,
                     particleVFraction: pVFraction, particleColor: pColor,
                     popularity: popularity, yearReleased: Int(yearFrom), yearLastProduced: Int(yearTo))
    }

    static func readCategory(_ r: inout ByteReader, index: Int) throws -> BrickLink.Category {
        let id: UInt32 = try r.read(), name = try r.utf16String()
        let from: UInt8 = try r.read(), to: UInt8 = try r.read(), recency: UInt8 = try r.read(), mask: UInt8 = try r.read()
        func year(_ y: UInt8) -> Int? { y == 0 ? nil : Int(y) + 1900 }
        return .init(index: index, id: id, name: name, yearReleased: year(from), yearLastProduced: year(to), yearRecency: year(recency),
                     inventoryItemTypeIndexes: (0 ..< 8).filter { mask & 1 << $0 != 0 })
    }

    static func readItemType(_ r: inout ByteReader, index: Int) throws -> BrickLink.ItemType {
        let code: UInt8 = try r.read(), name = try r.utf16String(), flags: UInt8 = try r.read()
        let (o, n) = try r.skipArray(elementSize: 2)
        let cats = (0 ..< n).map { r.file.load(o + 4 + $0 * 2, as: UInt16.self) }
        return .init(index: index, code: code, name: name, hasInventories: flags & 0x01 != 0, hasColors: flags & 0x02 != 0,
                     hasWeight: flags & 0x04 != 0, hasSubConditions: flags & 0x10 != 0, categoryIndexes: cats)
    }

    static func readItem(_ r: inout ByteReader) throws -> ItemRecord {
        let idOffset = try r.skipArray(elementSize: 1, nullable: true).offset
        try r.skipUTF16String()
        let type: UInt16 = try r.read(), color: UInt16 = try r.read()
        let yearFrom: UInt8 = try r.read(), yearTo: UInt8 = try r.read(), weight = try r.float()
        let arraysOffset = r.position
        for (i, size) in Field.elementSizes.enumerated() {
            try r.skipArray(elementSize: size, nullable: i == Field.alternateIDs.rawValue)
        }
        return .init(idOffset: UInt32(idOffset), arraysOffset: UInt32(arraysOffset), weight: weight,
                     defaultColorIndex: color & 0xfff, itemTypeIndex: UInt8(type & 0xf), yearFrom: yearFrom, yearTo: yearTo)
    }

    /// QDateTime (`Qt_5_11`): qint64 julian day, quint32 msecs since midnight, quint8 time spec
    /// (0 local, 1 UTC, 2 offset + qint32 seconds, 3 time zone). BrickStore writes UTC.
    static func readDateTime(_ r: inout ByteReader) throws -> Date {
        let jd: Int64 = try r.read(), ms: UInt32 = try r.read(), spec: UInt8 = try r.read()
        let offset = spec == 2 ? Int(try r.read(Int32.self)) : 0
        return Date(timeIntervalSince1970: Double(jd - 2_440_588) * 86_400 + Double(ms) / 1000 - Double(offset))
    }

    /// API keys are XOR-ed with BLAKE2s-128("DBv12") — obfuscation only (see `scramble()` in database.cpp).
    static let scrambleKey: [UInt8] = [218, 76, 241, 51, 94, 120, 32, 94, 140, 151, 198, 206, 119, 214, 171, 6]

    static func unscramble(_ bytes: [UInt8]) -> [UInt8] {
        bytes.enumerated().map { $1 ^ scrambleKey[$0 % scrambleKey.count] }
    }
}

func chunkID(_ s: StaticString) -> UInt32 {
    s.withUTF8Buffer { b in b.reversed().reduce(0) { $0 << 8 | UInt32($1 & 0x7f) } }
}

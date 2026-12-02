import Foundation

extension BrickLink {
    public enum DatabaseError: Error, CustomStringConvertible {
        case cannotOpen(URL, errno: Int32)
        case wrongMagic
        case unsupportedVersion(UInt32)
        case corrupt(String)
        case missingChunks([String])
        case checksumMismatch
        case download(String)

        public var description: String {
            switch self {
            case let .cannotOpen(url, e): "Could not open \(url.path(percentEncoded: false)): \(String(cString: strerror(e)))"
            case .wrongMagic: "Invalid database format (wrong magic)"
            case let .unsupportedVersion(v): "Invalid database version: expected \(Database.version), got \(v)"
            case let .corrupt(why): "Corrupt database: \(why)"
            case let .missingChunks(c): "Not all required data chunks were found: missing \(c.joined(separator: ", "))"
            case .checksumMismatch: "Checksum mismatch after decompression"
            case let .download(why): "Database download failed: \(why)"
            }
        }
    }

    /// The BrickLink catalog, read from BrickStore's prebuilt `database-v12` file (BSDB chunks).
    ///
    /// The file stays memory-mapped: colors, categories and item types are decoded up front, while
    /// items keep only a 20-byte index record each and decode names and lists lazily from the map.
    public final class Database: Sendable {
        public static let version: UInt32 = 12
        public static let fileName = "database-v\(version)"

        public let generationDate: Date
        public let colors: [Color]
        /// Extra colors only known to LDraw (no BrickLink id).
        public let ldrawExtraColors: [Color]
        public let categories: [Category]
        public let itemTypes: [ItemType]
        public let itemChangelog: [ItemChangeLogEntry]
        public let colorChangelog: [ColorChangeLogEntry]
        public let latestChangelogID: UInt32
        public let relationships: [Relationship]
        public let relationshipMatches: [RelationshipMatch]
        /// BrickLink API credentials shipped with the database, keyed by id.
        public let apiKeys: [String: String]
        /// Active BrickLink API workarounds (all known ones when the database doesn't say).
        public let apiQuirks: Set<APIQuirk>

        let file: MappedFile
        let itemRecords: ContiguousArray<ItemRecord>

        public var items: Items { Items(database: self) }

        /// Reads (and validates) a decompressed database file.
        public init(contentsOf url: URL) throws {
            let file = try MappedFile(url: url)
            var r = ByteReader(file: file, position: 0, limit: file.count)

            guard try r.read(UInt32.self) == chunkID("BSDB") else { throw DatabaseError.wrongMagic }
            let version = try r.read(UInt32.self)
            guard version == Self.version else { throw DatabaseError.unsupportedVersion(version) }
            let rootSize = Int(try r.read(UInt64.self))
            let rootEnd = r.position + rootSize
            guard rootSize >= 0, rootEnd <= file.count else { throw DatabaseError.corrupt("root chunk size") }

            var generationDate: Date?
            var colors: [Color]?, ldrawExtraColors: [Color] = [], categories: [Category]?, itemTypes: [ItemType]?
            var items: ContiguousArray<ItemRecord>?
            var changelog: (UInt32, [ItemChangeLogEntry], [ColorChangeLogEntry])?
            var relationships: [Relationship]?, matches: [RelationshipMatch]?
            var apiKeys: [String: String]?, quirks: Set<APIQuirk>?

            func count(_ max: Int) throws -> Int {
                let c = Int(try r.read(UInt32.self))
                guard c <= max else { throw DatabaseError.corrupt("count \(c) exceeds maximum \(max) at \(r.position - 4)") }
                return c
            }

            while r.position < rootEnd {
                let id = try r.read(UInt32.self), version = try r.read(UInt32.self)
                let size = Int(try r.read(UInt64.self))
                let start = r.position
                guard size >= 0, start + size <= rootEnd else { throw DatabaseError.corrupt("chunk size at \(start - 16)") }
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
                        ItemChangeLogEntry(id: try r.read(), julianDay: try r.read(),
                                           fromItemTypeAndID: try r.utf8String(), toItemTypeAndID: try r.utf8String())
                    }
                    let colorLog = try (0 ..< cc).map { _ in
                        ColorChangeLogEntry(id: try r.read(), julianDay: try r.read(), fromColorID: try r.read(), toColorID: try r.read())
                    }
                    changelog = (latest, itemLog, colorLog)
                case (chunkID("REL "), 1):
                    relationships = try (0 ..< count(1_000)).map { _ in
                        Relationship(id: try r.read(), name: try r.utf16String(), count: try r.read())
                    }
                case (chunkID("RELM"), 1):
                    matches = try (0 ..< count(1_000_000)).map { _ in
                        let id: UInt32 = try r.read(), rel: UInt32 = try r.read()
                        let (offset, n) = try r.skipArray(elementSize: 4)
                        return RelationshipMatch(id: id, relationshipID: rel,
                                                 itemIndexes: PackedArray(file: file, prefixOffset: offset, count: n))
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
                    throw DatabaseError.corrupt("chunk trailer mismatch at \(r.position - 16)")
                }
            }

            guard let colors, let categories, let itemTypes, let items, let changelog, let relationships,
                  let matches, let apiKeys else {
                let missing: [(String, Bool)] = [("COL ", colors == nil), ("CAT ", categories == nil), ("TYPE", itemTypes == nil),
                                                 ("ITEM", items == nil), ("CHGL", changelog == nil), ("REL ", relationships == nil),
                                                 ("RELM", matches == nil), ("AKEY", apiKeys == nil)]
                throw DatabaseError.missingChunks(missing.filter(\.1).map(\.0))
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

            try validateIndexes()
            madvise(UnsafeMutableRawPointer(mutating: file.base), file.count, MADV_RANDOM) // lazy access from now on
        }

        // MARK: Lookups (binary searches, like BrickStore's Core)

        public func color(id: UInt32) -> Color? { colors.binarySearch(id, key: \.id) }
        public func category(id: UInt32) -> Category? { categories.binarySearch(id, key: \.id) }
        public func itemType(id: Character) -> ItemType? {
            guard let code = id.asciiValue else { return nil }
            return itemTypes.first { $0.code == code }
        }
        public func relationship(id: UInt32) -> Relationship? { relationships.binarySearch(id, key: \.id) }
        public func relationshipMatch(id: UInt32) -> RelationshipMatch? { relationshipMatches.binarySearch(id, key: \.id) }

        /// Searches BrickLink colors, then LDraw-only extras, like `Core::colorFromLDrawId`.
        public func color(ldrawID: Int32) -> Color? {
            colors.first { $0.ldrawID == ldrawID } ?? ldrawExtraColors.first { $0.ldrawID == ldrawID }
        }

        /// Items are sorted by (item type code, id bytes).
        public func item(typeID: Character, id: String) -> Item? {
            guard let type = itemType(id: typeID) else { return nil }
            let idBytes = Array(id.utf8) + [0] // non-empty, so baseAddress is never nil
            return idBytes.withUnsafeBytes { buffer -> Item? in
                let needle = UnsafeRawBufferPointer(rebasing: buffer.dropLast())
                var lo = 0, hi = itemRecords.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if compareItem(at: mid, typeCode: type.code, id: needle) < 0 { lo = mid + 1 } else { hi = mid }
                }
                guard lo < itemRecords.count, compareItem(at: lo, typeCode: type.code, id: needle) == 0 else { return nil }
                return Item(database: self, index: lo)
            }
        }

        /// Changelog entries for an old type+id (e.g. `P3001old`), to follow BrickLink renumberings.
        public func itemChanges(fromItemTypeAndID typeAndID: String) -> [ItemChangeLogEntry] {
            itemChangelog.filter { $0.fromItemTypeAndID == typeAndID }
        }

        func compareItem(at index: Int, typeCode: UInt8, id: UnsafeRawBufferPointer) -> Int {
            let rec = itemRecords[index]
            let code = rec.itemTypeIndex == 0xf ? 0 : itemTypes[Int(rec.itemTypeIndex)].code
            if code != typeCode { return Int(Int8(bitPattern: code)) - Int(Int8(bitPattern: typeCode)) }
            let len = Int(file.load(Int(rec.idOffset), as: UInt32.self) == .max ? 0 : file.load(Int(rec.idOffset), as: UInt32.self))
            let c = memcmp(file.base + Int(rec.idOffset) + 4, id.baseAddress!, min(len, id.count)) // baseAddress set by caller
            return c != 0 ? Int(c) : len - id.count
        }
    }
}

// MARK: - Items

extension BrickLink {
    /// Per-item index into the mapped file. Everything else is decoded from the map on access.
    struct ItemRecord {
        var idOffset: UInt32     // length prefix of the id; the name follows it
        var arraysOffset: UInt32 // length prefix of appears-in; the other arrays follow it
        var weight: Float
        var defaultColorIndex: UInt16 // 0xfff = none
        var itemTypeIndex: UInt8      // 0xf = none
        var yearFrom: UInt8
        var yearTo: UInt8
    }

    public struct Items: RandomAccessCollection, Sendable {
        public let database: Database
        public var startIndex: Int { 0 }
        public var endIndex: Int { database.itemRecords.count }
        public subscript(index: Int) -> Item { Item(database: database, index: index) }
    }

    /// A catalog item: a lightweight handle (database + index) that decodes fields on access.
    public struct Item: Hashable, Sendable {
        public let database: Database
        /// Position in `Database.items`.
        public let index: Int

        var record: ItemRecord { database.itemRecords[index] }
        var file: MappedFile { database.file }

        public var id: String { file.utf8String(at: Int(record.idOffset)) }
        public var name: String { file.utf16String(at: nameOffset) }
        public var itemTypeIndex: Int? { record.itemTypeIndex == 0xf ? nil : Int(record.itemTypeIndex) }
        public var itemType: ItemType? { itemTypeIndex.map { database.itemTypes[$0] } }
        public var itemTypeID: Character? { itemType?.id }
        /// e.g. `P3001`, the key used by the changelog.
        public var itemTypeAndID: String { (itemTypeID.map(String.init) ?? "") + id }
        public var defaultColorIndex: Int? { record.defaultColorIndex == 0xfff ? nil : Int(record.defaultColorIndex) }
        public var defaultColor: Color? { defaultColorIndex.map { database.colors[$0] } }
        public var weight: Double { Double(record.weight) }
        public var yearReleased: Int? { record.yearFrom == 0 ? nil : Int(record.yearFrom) + 1900 }
        public var yearLastProduced: Int? { record.yearTo == 0 ? yearReleased : Int(record.yearTo) + 1900 }

        /// Main category first, then any additional ones.
        public var categoryIndexes: PackedArray<UInt16> { array(.categories) }
        public var category: Category? { categoryIndexes.first.map { database.categories[Int($0)] } }
        public var categories: [Category] { categoryIndexes.map { database.categories[Int($0)] } }

        public var knownColorIndexes: PackedArray<UInt16> { array(.knownColors) }
        /// Colors this item is known to exist in (the "not applicable" color 0 for colorless types).
        public var knownColors: [Color] {
            if itemType?.hasColors == true { return knownColorIndexes.map { database.colors[Int($0)] } }
            return database.color(id: 0).map { [$0] } ?? []
        }

        public var consistsOf: PackedArray<ConsistsOf> { array(.consistsOf) }
        public var hasInventory: Bool { !consistsOf.isEmpty }
        public var relationshipMatchIDs: PackedArray<UInt16> { array(.relationshipMatchIDs) }
        public var relationshipMatches: [RelationshipMatch] { relationshipMatchIDs.compactMap { database.relationshipMatch(id: UInt32($0)) } }
        public var dimensions: PackedArray<Dimensions> { array(.dimensions) }
        public var pccs: PackedArray<PCC> { array(.pccs) }
        /// The color a part color code maps to for this item (PCCs are sorted by code).
        public func color(forPCC code: UInt32) -> Color? {
            let p = pccs
            var lo = 0, hi = p.count
            while lo < hi { let mid = (lo + hi) / 2; if p[mid].code < code { lo = mid + 1 } else { hi = mid } }
            return lo < p.count && p[lo].code == code ? database.colors[p[lo].colorIndex] : nil
        }
        /// Alternate BrickLink ids (V12), as stored by BrickStore.
        public var alternateIDs: String { file.utf8String(at: arrayLocation(.alternateIDs).prefixOffset) }

        /// Sets/minifigs/... this item appears in, grouped by color (only `colorIndex` if given).
        public func appearsIn(colorIndex: Int? = nil) -> [AppearsIn] {
            let raw: PackedArray<UInt32> = array(.appearsIn)
            var result: [AppearsIn] = []
            var i = 0
            while i < raw.count {
                let header = raw[i]
                let color = Int(header & 0xfff), size = Int(header >> 12)
                i += 1
                if colorIndex == nil || colorIndex == color {
                    result.append(AppearsIn(colorIndex: color, entries: (i ..< i + size).compactMap {
                        let e = raw[$0], qty = Int(e & 0xfff)
                        return qty == 0 ? nil : (qty, Int(e >> 12))
                    }))
                }
                i += size
            }
            return result
        }

        public static func == (a: Item, b: Item) -> Bool { a.database === b.database && a.index == b.index }
        public func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(database)); h.combine(index) }

        // On-disk layout after the fixed fields: these length-prefixed arrays, in this order.
        enum Field: Int, CaseIterable {
            case appearsIn, consistsOf, knownColors, categories, relationshipMatchIDs, dimensions, pccs, alternateIDs
            static let elementSizes = [4, 8, 2, 2, 2, 8, 8, 1]
        }

        var nameOffset: Int {
            let o = Int(record.idOffset), len = file.load(o, as: UInt32.self)
            return o + 4 + (len == .max ? 0 : Int(len))
        }

        func arrayLocation(_ field: Field) -> (prefixOffset: Int, count: Int) {
            var o = Int(record.arraysOffset)
            for f in 0 ..< field.rawValue {
                let n = file.load(o, as: UInt32.self)
                o += 4 + (n == .max ? 0 : Int(n) * Field.elementSizes[f])
            }
            let n = file.load(o, as: UInt32.self)
            return (o, n == .max ? 0 : Int(n))
        }

        func array<T>(_ field: Field) -> PackedArray<T> {
            let (o, n) = arrayLocation(field)
            return PackedArray(file: file, prefixOffset: o, count: n)
        }
    }
}

// MARK: - Chunk readers

extension BrickLink.Database {
    static func readColor(_ r: inout ByteReader, index: Int) throws -> BrickLink.Color {
        let id: UInt32 = try r.read(), name = try r.utf16String(), ldrawID: Int32 = try r.read()
        let rgb = try r.color(), flags: UInt32 = try r.read(), popularity = try r.float()
        let yearFrom: UInt16 = try r.read(), yearTo: UInt16 = try r.read()
        let ldrawColor = try r.color(), ldrawEdgeColor = try r.color(), luminance = try r.float()
        let pMin = try r.float(), pMax = try r.float(), pColor = try r.color()
        let pFraction = try r.float(), pVFraction = try r.float()
        return .init(index: index, id: id, name: name, rgb: rgb, type: .init(rawValue: flags & 0x3ff), ldrawID: ldrawID,
                     ldrawColor: ldrawColor, ldrawEdgeColor: ldrawEdgeColor, luminance: luminance,
                     particleMinSize: pMin, particleMaxSize: pMax, particleFraction: pFraction,
                     particleVFraction: pVFraction, particleColor: pColor,
                     rawPopularity: popularity, rawYearFrom: yearFrom, rawYearTo: yearTo)
    }

    static func readCategory(_ r: inout ByteReader, index: Int) throws -> BrickLink.Category {
        .init(index: index, id: try r.read(), name: try r.utf16String(), rawYearFrom: try r.read(),
              rawYearTo: try r.read(), rawYearRecency: try r.read(), inventoryMask: try r.read())
    }

    static func readItemType(_ r: inout ByteReader, index: Int) throws -> BrickLink.ItemType {
        let code: UInt8 = try r.read(), name = try r.utf16String(), flags: UInt8 = try r.read()
        let (o, n) = try r.skipArray(elementSize: 2)
        let cats = (0 ..< n).map { r.file.load(o + 4 + $0 * 2, as: UInt16.self) }
        return .init(index: index, code: code, name: name, hasInventories: flags & 0x01 != 0, hasColors: flags & 0x02 != 0,
                     hasWeight: flags & 0x04 != 0, hasSubConditions: flags & 0x10 != 0, categoryIndexes: cats)
    }

    static func readItem(_ r: inout ByteReader) throws -> BrickLink.ItemRecord {
        let idOffset = try r.skipArray(elementSize: 1, nullable: true).offset
        try r.skipUTF16String()
        let type: UInt16 = try r.read(), color: UInt16 = try r.read()
        let yearFrom: UInt8 = try r.read(), yearTo: UInt8 = try r.read(), weight = try r.float()
        let arraysOffset = r.position
        for (i, size) in BrickLink.Item.Field.elementSizes.enumerated() {
            try r.skipArray(elementSize: size, nullable: i == BrickLink.Item.Field.alternateIDs.rawValue)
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

    /// Mirrors `Database::checkIndexConsistency`: reject a corrupt file now instead of trapping later.
    func validateIndexes() throws {
        let colorCount = colors.count, categoryCount = categories.count, typeCount = itemTypes.count
        let itemCount = itemRecords.count
        func check(_ i: Int, _ count: Int, _ what: StaticString) throws {
            guard i < count else { throw BrickLink.DatabaseError.corrupt("\(what) index \(i) is out of range (\(count))") }
        }
        for t in itemTypes { for c in t.categoryIndexes { try check(Int(c), categoryCount, "item-type category") } }
        for index in 0 ..< itemCount {
            let item = BrickLink.Item(database: self, index: index), rec = itemRecords[index]
            if rec.itemTypeIndex != 0xf { try check(Int(rec.itemTypeIndex), typeCount, "item-type") }
            if rec.defaultColorIndex != 0xfff { try check(Int(rec.defaultColorIndex), colorCount, "default-color") }
            for c in item.categoryIndexes { try check(Int(c), categoryCount, "category") }
            for c in item.knownColorIndexes { try check(Int(c), colorCount, "known-color") }
            for co in item.consistsOf {
                try check(co.itemIndex, itemCount, "consists-of item")
                try check(co.colorIndex, colorCount, "consists-of color")
            }
            for p in item.pccs { try check(p.colorIndex, colorCount, "PCC color") }
            let ai: BrickLink.PackedArray<UInt32> = item.array(.appearsIn)
            var i = 0
            while i < ai.count {
                try check(Int(ai[i] & 0xfff), colorCount, "appears-in color")
                let size = Int(ai[i] >> 12)
                i += 1
                guard size <= ai.count - i else { throw BrickLink.DatabaseError.corrupt("appears-in record size \(size) exceeds the array") }
                for j in i ..< i + size { try check(Int(ai[j] >> 12), itemCount, "appears-in item") }
                i += size
            }
        }
        for m in relationshipMatches { for i in m.itemIndexes { try check(Int(i), itemCount, "relationship-match item") } }
    }
}

func chunkID(_ s: StaticString) -> UInt32 {
    s.withUTF8Buffer { b in b.reversed().reduce(0) { $0 << 8 | UInt32($1 & 0x7f) } }
}

extension RandomAccessCollection where Index == Int {
    /// Binary search over a collection sorted by `key`.
    func binarySearch<K: Comparable>(_ needle: K, key: (Element) -> K) -> Element? {
        var lo = startIndex, hi = endIndex
        while lo < hi {
            let mid = (lo + hi) / 2
            if key(self[mid]) < needle { lo = mid + 1 } else { hi = mid }
        }
        return lo < endIndex && key(self[lo]) == needle ? self[lo] : nil
    }
}

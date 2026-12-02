import Foundation

/// BrickLink catalog types, namespaced to avoid clashing with SwiftUI's `Color` and friends.
/// References between them are indices into the owning `BrickLink.Database`'s arrays.
public enum BrickLink {}

extension BrickLink {
    /// An 8-bit-per-channel color (BrickStore stores `QColor`s).
    public struct RGBA: Hashable, Sendable {
        public var red, green, blue, alpha: UInt8
    }

    public struct ColorType: OptionSet, Hashable, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }

        public static let solid = Self(rawValue: 0x0001)
        public static let transparent = Self(rawValue: 0x0002)
        public static let glitter = Self(rawValue: 0x0004)
        public static let speckle = Self(rawValue: 0x0008)
        public static let metallic = Self(rawValue: 0x0010)
        public static let chrome = Self(rawValue: 0x0020)
        public static let pearl = Self(rawValue: 0x0040)
        public static let milky = Self(rawValue: 0x0080)
        public static let modulex = Self(rawValue: 0x0100)
        public static let satin = Self(rawValue: 0x0200)
    }

    public struct Color: Identifiable, Hashable, Sendable {
        public static let invalidID = UInt32.max

        /// Position in `Database.colors` (or `ldrawExtraColors`).
        public let index: Int
        /// BrickLink color id.
        public let id: UInt32
        public let name: String
        public let rgb: RGBA?
        public let type: ColorType
        public let ldrawID: Int32
        public let ldrawColor: RGBA?
        public let ldrawEdgeColor: RGBA?
        public let luminance: Float
        public let particleMinSize: Float
        public let particleMaxSize: Float
        public let particleFraction: Float
        public let particleVFraction: Float
        public let particleColor: RGBA?
        let rawPopularity: Float
        let rawYearFrom: UInt16
        let rawYearTo: UInt16

        public var popularity: Float { max(rawPopularity, 0) }
        public var yearReleased: Int? { rawYearFrom == 0 ? nil : Int(rawYearFrom) }
        public var yearLastProduced: Int? { rawYearTo == 0 ? nil : Int(rawYearTo) }
        public var hasParticles: Bool { particleMinSize != 0 && particleMaxSize != 0 }
    }

    public struct Category: Identifiable, Hashable, Sendable {
        public static let invalidID = UInt32.max

        public let index: Int
        public let id: UInt32
        public let name: String
        let rawYearFrom, rawYearTo, rawYearRecency: UInt8
        /// Bit n set: category has inventories for the item type at index n.
        let inventoryMask: UInt8

        public var yearReleased: Int? { rawYearFrom == 0 ? nil : Int(rawYearFrom) + 1900 }
        public var yearLastProduced: Int? { rawYearTo == 0 ? nil : Int(rawYearTo) + 1900 }
        public var yearRecency: Int? { rawYearRecency == 0 ? nil : Int(rawYearRecency) + 1900 }
        public var hasInventories: Bool { inventoryMask != 0 }
        public func hasInventories(itemTypeIndex: Int) -> Bool {
            (0 ..< 8).contains(itemTypeIndex) && inventoryMask & (1 << itemTypeIndex) != 0
        }
    }

    public struct ItemType: Identifiable, Hashable, Sendable {
        public let index: Int
        /// The single-character BrickLink type code as an ASCII byte (`P`, `S`, `M`, ...).
        public let code: UInt8
        public let name: String
        public let hasInventories: Bool
        public let hasColors: Bool
        public let hasWeight: Bool
        public let hasSubConditions: Bool
        public let categoryIndexes: [UInt16]

        public var id: Character { Character(Unicode.Scalar(code)) }
    }

    public struct ItemChangeLogEntry: Identifiable, Hashable, Sendable {
        public let id: UInt32
        let julianDay: UInt32
        /// Item type code followed by the item id, e.g. `P3001`.
        public let fromItemTypeAndID: String
        public let toItemTypeAndID: String

        public var date: Date { julianDayToDate(julianDay) }
        public var fromItemTypeID: Character? { fromItemTypeAndID.first }
        public var fromItemID: Substring { fromItemTypeAndID.dropFirst() }
        public var toItemTypeID: Character? { toItemTypeAndID.first }
        public var toItemID: Substring { toItemTypeAndID.dropFirst() }
    }

    public struct ColorChangeLogEntry: Identifiable, Hashable, Sendable {
        public let id: UInt32
        let julianDay: UInt32
        public let fromColorID: UInt32
        public let toColorID: UInt32

        public var date: Date { julianDayToDate(julianDay) }
    }

    public struct Relationship: Identifiable, Hashable, Sendable {
        public let id: UInt32
        public let name: String
        public let count: UInt32
    }

    public struct RelationshipMatch: Identifiable, Sendable {
        public let id: UInt32
        public let relationshipID: UInt32
        public let itemIndexes: PackedArray<UInt32>
    }

    public enum APIQuirk: UInt32, CaseIterable, Hashable, Sendable {
        case orderQtyHasComma = 1
        case orderXMLHasUnescapedFields
        case inventoryCommentsAreDoubleEscaped
        case inventoryRemarksAreDoubleEscaped
        case passwordLimitedTo15Characters
        case catalogDownloadEntitiesAreDoubleEscaped
    }
}

// MARK: - Packed per-item records

extension BrickLink {
    /// One entry of an item's inventory (`Item::ConsistsOf`, a 64-bit bitfield).
    public struct ConsistsOf: Hashable, Sendable, PackedElement {
        public let rawValue: UInt64
        public static var _packedSize: Int { 8 }
        public init(_packed p: UnsafeRawPointer) { rawValue = UInt64(littleEndian: p.loadUnaligned(as: UInt64.self)) }

        public var quantity: Int { Int(rawValue & 0xfff) }
        public var itemIndex: Int { Int(rawValue >> 12 & 0xfffff) }
        public var colorIndex: Int { Int(rawValue >> 32 & 0xfff) }
        public var isExtra: Bool { rawValue >> 44 & 1 != 0 }
        public var isAlternate: Bool { rawValue >> 45 & 1 != 0 }
        public var alternateID: Int { Int(rawValue >> 46 & 0x3f) }
        public var isCounterPart: Bool { rawValue >> 52 & 1 != 0 }
    }

    /// Part color code → color (`Item::PCC`).
    public struct PCC: Hashable, Sendable, PackedElement {
        public let code: UInt32
        public let colorIndex: Int
        public static var _packedSize: Int { 8 }
        public init(_packed p: UnsafeRawPointer) {
            code = UInt32(littleEndian: p.loadUnaligned(as: UInt32.self))
            colorIndex = Int(UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) & 0xfff)
        }
    }

    /// Dimensions parsed from an item name (three half floats plus the matched range in the name).
    public struct Dimensions: Hashable, Sendable, PackedElement {
        public let x, y, z: Float
        /// UTF-16 offset and length of the dimensions text inside the item name.
        public let offset, length: Int
        public static var _packedSize: Int { 8 }
        public init(_packed p: UnsafeRawPointer) {
            func half(_ o: Int) -> Float { halfToFloat(UInt16(littleEndian: p.loadUnaligned(fromByteOffset: o, as: UInt16.self))) }
            x = half(0); y = half(2); z = half(4)
            offset = Int(p.load(fromByteOffset: 6, as: UInt8.self)); length = Int(p.load(fromByteOffset: 7, as: UInt8.self))
        }
        public var isValid: Bool { x != 0 && y != 0 }
    }

    /// Items an item appears in, for one color.
    public struct AppearsIn: Sendable {
        public let colorIndex: Int
        public let entries: [(quantity: Int, itemIndex: Int)]
    }
}

extension UInt16: PackedElement {
    public static var _packedSize: Int { 2 }
    public init(_packed p: UnsafeRawPointer) { self = UInt16(littleEndian: p.loadUnaligned(as: UInt16.self)) }
}

extension UInt32: PackedElement {
    public static var _packedSize: Int { 4 }
    public init(_packed p: UnsafeRawPointer) { self = UInt32(littleEndian: p.loadUnaligned(as: UInt32.self)) }
}

/// An element type stored inline in the database file. Implementation detail of `PackedArray`.
public protocol PackedElement: Sendable {
    static var _packedSize: Int { get }
    init(_packed: UnsafeRawPointer)
}

extension BrickLink {
    /// A zero-copy view of a length-prefixed array inside the memory-mapped database file.
    public struct PackedArray<Element: PackedElement>: RandomAccessCollection, Sendable {
        let file: MappedFile
        let offset: UInt32 // first element
        public let count: Int

        init(file: MappedFile, prefixOffset: Int, count: Int) {
            self.file = file
            self.offset = UInt32(prefixOffset + 4)
            self.count = count
        }

        public var startIndex: Int { 0 }
        public var endIndex: Int { count }
        public subscript(i: Int) -> Element {
            precondition(i >= 0 && i < count, "PackedArray index out of range")
            return Element(_packed: file.base + Int(offset) + i * Element._packedSize)
        }
    }
}

func julianDayToDate(_ jd: UInt32) -> Date {
    Date(timeIntervalSince1970: (Double(jd) - 2_440_588) * 86_400) // 1970-01-01 is JD 2440588
}

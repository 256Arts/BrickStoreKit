import Foundation

extension BrickLink {
    /// What a part-out includes besides the plain parts (`PartOutTraits`).
    public struct PartOutTraits: OptionSet, Hashable, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }

        /// The set's instructions (`I` item with the same id).
        public static let instructions = Self(rawValue: 0x01)
        /// The set's original box (`O` item with the same id).
        public static let originalBox = Self(rawValue: 0x02)
        public static let counterParts = Self(rawValue: 0x04)
        public static let alternates = Self(rawValue: 0x08)
        /// Only reported by `Item.partOutTraits`; extras are controlled by `PartOutOptions.extraParts`.
        public static let extras = Self(rawValue: 0x10)
        /// Part out sets inside the set instead of adding them as one lot.
        public static let setsInSet = Self(rawValue: 0x20)
        /// Part out minifigs instead of adding them as one lot.
        public static let minifigs = Self(rawValue: 0x40)
    }

    /// How to part out an item.
    public struct PartOutOptions: Hashable, Sendable {
        /// How many of the item to part out.
        public var quantity: Int
        public var condition: Condition
        /// `.include` keeps extra parts as normal lots, `.extra` marks them, `.exclude` drops them.
        public var extraParts: Status
        public var traits: PartOutTraits
        /// Status of the resulting lots.
        public var status: Status

        public init(quantity: Int = 1, condition: Condition = .new, extraParts: Status = .extra,
                    traits: PartOutTraits = [], status: Status = .include) {
            self.quantity = quantity
            self.condition = condition
            self.extraParts = extraParts
            self.traits = traits
            self.status = status
        }
    }
}

extension BrickLink.Item {
    /// The options that make a difference when parting out this item (`Item::partOutTraits`); empty
    /// means a part-out needs no questions.
    public var partOutTraits: BrickLink.PartOutTraits {
        var traits: BrickLink.PartOutTraits = []
        if itemTypeID == "S" {
            if database.item(typeID: "I", id: id) != nil { traits.insert(.instructions) }
            if database.item(typeID: "O", id: id) != nil { traits.insert(.originalBox) }
        }
        for part in consistsOf {
            if part.isExtra { traits.insert(.extras) }
            if part.isCounterPart { traits.insert(.counterParts) }
            if part.isAlternate { traits.insert(.alternates) }
            let partItem = database.items[part.itemIndex]
            let type = partItem.itemTypeID
            if partItem.hasInventory, type == "M" || type == "S" {
                traits.insert(type == "M" ? .minifigs : .setsInSet)
                traits.formUnion(partItem.partOutTraits)
            }
        }
        return traits
    }

    /// The lots this item consists of (`IO::fromPartInventory`). Parts in the item's default color
    /// (id 0) take `color` where the part has colors. Equal parts are merged into one lot.
    public func partOut(color: BrickLink.Color? = nil, options: BrickLink.PartOutOptions) -> [BrickLink.Lot] {
        var lots: [BrickLink.Lot] = []
        partOut(color: color, quantity: options.quantity, options: options, into: &lots)
        return lots
    }

    private func partOut(color: BrickLink.Color?, quantity: Int, options: BrickLink.PartOutOptions, into lots: inout [BrickLink.Lot]) {
        let db = database
        for (type, included) in [("I", options.traits.contains(.instructions)), ("O", options.traits.contains(.originalBox))] where included {
            if let extra = db.item(typeID: Character(type), id: id) {
                var lot = BrickLink.Lot(item: extra, color: db.color(id: 0))
                lot.quantity = quantity
                lot.condition = options.condition
                lot.status = options.status
                lots.append(lot)
            }
        }

        for part in consistsOf {
            let partItem = db.items[part.itemIndex]
            var partColor = part.colorIndex < db.colors.count ? db.colors[part.colorIndex] : nil
            if (!options.traits.contains(.alternates) && part.isAlternate)
                || (!options.traits.contains(.counterParts) && part.isCounterPart) { continue }
            if let color, color.id != 0, partItem.itemType?.hasColors == true, partColor?.id == 0 {
                partColor = color
            }
            let type = partItem.itemTypeID
            if (options.traits.contains(.setsInSet) && type == "S") || (options.traits.contains(.minifigs) && type == "M") {
                // Upstream recurses with the part's own color.
                partItem.partOut(color: part.colorIndex < db.colors.count ? db.colors[part.colorIndex] : nil,
                                 quantity: quantity * part.quantity, options: options, into: &lots)
                continue
            }
            if part.isExtra, options.extraParts == .exclude { continue }
            let asExtra = part.isExtra && options.extraParts == .extra

            if let i = lots.firstIndex(where: {
                $0.item == partItem && $0.color == partColor && $0.alternate == part.isAlternate
                    && $0.alternateID == part.alternateID && $0.counterPart == part.isCounterPart
                    && asExtra == ($0.status == .extra)
            }) {
                lots[i].quantity += quantity * part.quantity
            } else {
                var lot = BrickLink.Lot(item: partItem, color: partColor)
                lot.quantity = part.quantity * quantity
                let isStickered = part.isCounterPart && partItem.name.contains("(Sticker")
                lot.condition = isStickered ? .used : options.condition
                lot.status = asExtra ? .extra : options.status
                lot.alternate = part.isAlternate
                lot.alternateID = part.alternateID
                lot.counterPart = part.isCounterPart
                lots.append(lot)
            }
        }
    }
}

extension BrickLink.Inventory {
    /// A new inventory with the parts of `item` (`Document::fromPartInventory`).
    public init(partingOut item: BrickLink.Item, color: BrickLink.Color? = nil, options: BrickLink.PartOutOptions) {
        self.init(lots: item.partOut(color: color, options: options))
    }
}

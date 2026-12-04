import Foundation

extension BrickLink {
    /// bricklink.com pages the app links to (`Core::urlFor…`).
    public enum WebPage {
        /// Where BrickLink hands out the BrickStore access token ("Renew Token", "Copy to Clipboard").
        public static let accessManagement = URL(string: "https://www.bricklink.com/v3/brickstore-access-management.page")!
        public static let inventoryUpload = URL(string: "https://www.bricklink.com/invXML.asp")!
        public static let inventoryUpdate = URL(string: "https://www.bricklink.com/invXML.asp#update")!
        public static let wantedListUpload = URL(string: "https://www.bricklink.com/wantedXML.asp")!
        public static let inventoryRequest = URL(string: "https://www.bricklink.com/catalogInvAdd.asp")!

        public static func order(_ id: String) -> URL { url("orderDetail.asp", ["ID": id]) }
        /// "My Orders": where an order's status (Packed, Shipped…) is changed; the detail page can't.
        public static func orderList(_ kind: Order.Kind) -> URL {
            url("orders.asp", ["viewType": kind == .received ? "I" : "O"])
        }
        public static func cart(sellerID: Int) -> URL { url("v2/globalcart.page", ["sid": String(sellerID)]) }
        public static func wantedList(_ id: Int) -> URL { url("v2/wanted/edit.page", ["wantedMoreID": String(id)]) }
        public static func storeLot(_ lotID: UInt32) -> URL { url("inventory_detail.asp", ["invID": String(lotID)]) }

        private static func url(_ path: String, _ query: KeyValuePairs<String, String>) -> URL {
            var c = URLComponents(string: "https://www.bricklink.com/" + path)!
            c.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
            return c.url!
        }
    }

    /// XML for one of BrickLink's upload forms. Like the desktop app, the app puts `xml` on the
    /// pasteboard and opens `page`; the user reviews and submits it there. (BrickLink documents no
    /// upload endpoint for BrickStore's access token; the desktop app never posts these forms itself.)
    /// Afterwards `Workspace.syncStore()` re-downloads the store and clears what BrickLink accepted.
    public struct Upload: Hashable, Sendable {
        public enum Warning: Hashable, Sendable {
            /// Nothing changed since the difference base.
            case noDifferences
            /// Some lots have no BrickLink lot id (they were not downloaded from the store).
            case lotsWithoutLotID
            case duplicateLotIDs
        }

        /// What a mass update changes, counted per lot (a lot can count in several fields).
        public struct Changes: Hashable, Sendable {
            public var lots = 0
            public var quantity = 0
            /// Lots whose quantity drops to 0, which BrickLink removes from the store.
            public var removals = 0
            public var price = 0
            /// Any other uploaded field: cost, condition, comments, remarks, tiers, sale, bulk…
            public var otherFields = 0

            public init() {}
        }

        /// BrickLink takes minutes to apply a few thousand lots at once; smaller batches each go through quickly.
        public static let defaultBatchSize = 1000

        /// The `<ITEM>` elements, one per lot.
        public var items: [String]
        public var page: URL
        /// Problems to confirm before uploading (`DocumentModel::hasDifferenceUpdateWarnings`).
        public var warnings: [Warning] = []
        /// Empty for full uploads, which send every lot.
        public var changes = Changes()

        public init(items: [String], page: URL, warnings: [Warning] = [], changes: Changes = Changes()) {
            self.items = items
            self.page = page
            self.warnings = warnings
            self.changes = changes
        }

        /// Every lot in one XML document.
        public var xml: String { BrickLink.inventoryXML(items) }

        /// The lots split into XML documents of at most `size` lots each, in order.
        public func batches(of size: Int = defaultBatchSize) -> [Batch] {
            stride(from: 0, to: items.count, by: max(size, 1)).map { start in
                let range = start ..< min(start + max(size, 1), items.count)
                return Batch(lots: range, xml: BrickLink.inventoryXML(items[range]))
            }
        }

        public struct Batch: Hashable, Sendable {
            /// Positions in `items` (0-based).
            public var lots: Range<Int>
            public var xml: String
        }
    }
}

extension BrickLink.Inventory {
    /// A mass update of the lots changed since the difference base (store inventory edits).
    public func massUpdate(database: BrickLink.Database?) -> BrickLink.Upload {
        BrickLink.Upload(items: brickLinkUpdateXMLItems(database: database), page: BrickLink.WebPage.inventoryUpdate,
                         warnings: updateWarnings, changes: updateChanges)
    }

    /// A mass upload of every lot (new store lots).
    public func massUpload(database: BrickLink.Database?) -> BrickLink.Upload {
        BrickLink.Upload(items: lots.brickLinkXMLItems(database: database), page: BrickLink.WebPage.inventoryUpload)
    }

    /// A mass upload of the lots added since the difference base (new store lots next to an update).
    public func addedLotsUpload(database: BrickLink.Database?) -> BrickLink.Upload {
        let added = addedLots.filter { $0.incomplete == nil && $0.status != .exclude }
        return BrickLink.Upload(items: added.brickLinkXMLItems(database: database), page: BrickLink.WebPage.inventoryUpload)
    }

    /// A wanted list upload; `wantedListID` `nil` targets the default list.
    public func wantedListUpload(wantedListID: Int? = nil) -> BrickLink.Upload {
        BrickLink.Upload(items: lots.wantedListXMLItems(wantedListID: wantedListID.map(String.init)), page: BrickLink.WebPage.wantedListUpload)
    }

    /// The lots `brickLinkUpdateXML` sends, broken down by changed field.
    var updateChanges: BrickLink.Upload.Changes {
        var changes = BrickLink.Upload.Changes()
        for lot in lots where lot.incomplete == nil && lot.status != .exclude {
            guard let base = differenceBase[lot.id], isChanged(lot) else { continue }
            changes.lots += 1
            let quantity = lot.quantity != base.quantity
            let price = !fuzzyEqual(lot.price, base.price)
            if quantity { changes.quantity += 1 }
            if quantity, lot.quantity <= 0 { changes.removals += 1 }
            if price { changes.price += 1 }
            var other = base
            other.quantity = lot.quantity
            other.price = lot.price
            if BrickLink.Inventory.isChanged(lot, base: other) { changes.otherFields += 1 }
        }
        let removed = removedStoreLots.count
        changes.lots += removed
        changes.quantity += removed
        changes.removals += removed
        return changes
    }

    var updateWarnings: [BrickLink.Upload.Warning] {
        let candidates = lots.filter { $0.incomplete == nil && $0.status != .exclude }
        var warnings: [BrickLink.Upload.Warning] = []
        if !candidates.contains(where: isChanged), removedStoreLots.isEmpty { warnings.append(.noDifferences) }
        if candidates.contains(where: { $0.lotID == 0 }) { warnings.append(.lotsWithoutLotID) }
        let ids = candidates.map(\.lotID).filter { $0 != 0 }
        if Set(ids).count != ids.count { warnings.append(.duplicateLotIDs) }
        return warnings
    }
}

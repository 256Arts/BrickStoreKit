import Foundation
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

/// Everything up to and including `</Inventory>` (the GuiState that follows is app-specific).
func inventoryPart(_ s: String) -> Substring {
    s[..<(s.range(of: "</Inventory>")?.upperBound ?? s.endIndex)]
}

/// What a re-save should produce: XML parsers (Qt's too) normalize literal CR LF in text to LF,
/// so a raw CR from a text element can't survive a round trip (attributes escape it as `&#13;`).
func roundTripped(_ data: Data) -> String { text(data).replacing("\r\n", with: "\n") }

/// The changelog id every fixture was written with.
let fixtureChangelogID: UInt32 = 464_939

// MARK: - Without a catalog

@Suite struct InventoryModelTests {
    @Test func lotClampsLikeBrickStore() {
        var lot = BrickLink.Lot()
        lot.bulkQuantity = 0
        lot.sale = 150
        lot.customWeight = -3
        lot.tierPrices = [.init(quantity: 5, price: 1)]
        #expect(lot.bulkQuantity == 1)
        #expect(lot.sale == 100)
        #expect(!lot.hasCustomWeight)
        #expect(lot.tierPrices == [.init(quantity: 5, price: 1), .init(), .init()])
        lot.sale = -500
        #expect(lot.sale == -99)
    }

    @Test func totalWeightIsPerUnitInternally() {
        var lot = BrickLink.Lot()
        lot.quantity = -4
        lot.totalWeight = 10
        #expect(lot.customWeight == 2.5)
        lot.quantity = 0
        lot.totalWeight = 3
        #expect(lot.customWeight == 3)
    }

    @Test func changeTrackingMasksStatusReservedAndMarker() {
        var lot = BrickLink.Lot()
        lot.quantity = 3
        var inventory = BrickLink.Inventory(lots: [lot])
        #expect(inventory.changedLots.isEmpty)

        inventory.lots[0].status = .exclude
        inventory.lots[0].reserved = "bob"
        inventory.lots[0].markerText = "x"
        #expect(inventory.changedLots.isEmpty)

        inventory.lots[0].price = 0.5
        #expect(inventory.changedLots.map(\.id) == [lot.id])

        inventory.lots.append(BrickLink.Lot())
        #expect(inventory.addedLots.count == 1)
        #expect(inventory.changedLots.count == 1)

        inventory.resetDifferenceBase()
        #expect(inventory.changedLots.isEmpty && inventory.addedLots.isEmpty)
    }

    @Test func duplicatedLotGetsNewIdentity() {
        var lot = BrickLink.Lot()
        lot.comments = "hi"
        let copy = lot.duplicated()
        #expect(copy.id != lot.id)
        #expect(copy.comments == "hi")
    }

    @Test func writerEscapesLikeQXmlStreamWriter() {
        var xml = XMLWriter()
        xml.startElement("A", attributes: [("v", "a\"b\t\r\n<&>")])
        xml.characters("a\"b\t\r\n<&>")
        xml.endElement()
        #expect(xml.output == "<A v=\"a&quot;b&#9;&#13;&#10;&lt;&amp;&gt;\">a&quot;b\t\r\n&lt;&amp;&gt;</A>")
    }

    @Test func isoDates() throws {
        let d = try #require(ISODate.parse("2025-01-02T03:04:05+02:00"))
        #expect(ISODate.string(d) == "2025-01-02T01:04:05Z")
        #expect(ISODate.parse("2024-03-05T14:30:00.250Z") != nil)
        #expect(ISODate.parse("garbage") == nil)
    }

    @Test func storeDatesAreEST() throws {
        let d = try #require(ESTDate.parse("3/5/2024 2:30:00 PM"))
        #expect(ISODate.string(d) == "2024-03-05T19:30:00Z")
        #expect(ISODate.string(try #require(ESTDate.parse("12/31/2023"))) == "2023-12-31T00:00:00Z")
    }

    @Test func markerColors() {
        #expect(BrickLink.RGBA(hex: "#FF8000")?.hexName == "#ff8000")
        #expect(BrickLink.RGBA(hex: "#f80") == BrickLink.RGBA(red: 255, green: 136, blue: 0, alpha: 255))
        #expect(BrickLink.RGBA(hex: "red") == nil)
    }

    /// Without a catalog nothing resolves, yet every lot is written back as it was read.
    @Test(arguments: ["imported.bsx", "edited.bsx", "escaping.bsx", "eur-markers-qt.bsx", "legacy-usd-qt.bsx"])
    func roundTripWithoutCatalogIsByteIdentical(_ name: String) throws {
        let data = try fixture(name)
        let inventory = try BrickLink.Inventory(bsx: data, catalog: nil)
        #expect(inventory.lots.allSatisfy { $0.isIncomplete })
        #expect(text(inventory.bsxData(changelogID: fixtureChangelogID)) == roundTripped(data))
    }

    @Test func unknownItemsKeepTheirReferences() throws {
        let inventory = try BrickLink.Inventory(bsx: try fixture("imported.bsx"), catalog: nil)
        let unknown = try #require(inventory.lots.first { $0.itemID == "zzz-not-a-part" })
        #expect(unknown.itemTypeID == "P")
        #expect(unknown.colorID == 5)
        #expect(unknown.colorName == "Red")
        #expect(unknown.quantity == 7)
    }

    @Test func rejectsOtherDocuments() {
        #expect(throws: BrickLink.InventoryFormatError.self) {
            try BrickLink.Inventory(bsx: Data("<INVENTORY/>".utf8), catalog: nil)
        }
        #expect(throws: BrickLink.InventoryFormatError.self) {
            try BrickLink.Inventory(bsx: Data("<BrickStoreXML><Inventory><Lot/></Inventory></BrickStoreXML>".utf8), catalog: nil)
        }
        #expect(throws: BrickLink.XMLError.self) {
            try BrickLink.Inventory(bsx: Data("<BrickStoreXML><Inventory>".utf8), catalog: nil)
        }
    }
}

// MARK: - Against the real catalog

@Suite struct InventoryCatalogTests {
    @Test(arguments: ["imported.bsx", "edited.bsx", "escaping.bsx", "eur-markers-qt.bsx", "legacy-usd-qt.bsx"])
    func roundTripIsByteIdentical(_ name: String) async throws {
        let (db, _) = try await Fixture.catalog.value
        let data = try fixture(name)
        var report = BrickLink.ParseReport()
        let inventory = try BrickLink.Inventory(bsx: data, catalog: db, report: &report)
        #expect(report.fixedLotCount == 0)
        #expect(text(inventory.bsxData(changelogID: fixtureChangelogID)) == roundTripped(data))
    }

    @Test func importedFixtureResolves() async throws {
        let (db, _) = try await Fixture.catalog.value
        var report = BrickLink.ParseReport()
        let inventory = try BrickLink.Inventory(bsx: try fixture("imported.bsx"), catalog: db, report: &report)
        #expect(report.invalidLotCount == 2)
        #expect(inventory.lots.filter(\.isIncomplete).map(\.itemID) == ["zzz-not-a-part", "3001"])

        let lot = inventory.lots[0]
        #expect(lot.item?.name == "Brick 2 x 4" && lot.color?.name == "Red")
        #expect(lot.comments == "Größe & Farbe <b>bold</b> 🧱")
        #expect(lot.remarks == "Bin A-12 <top>")
        #expect(lot.lotID == 123_456_789 && lot.bulkQuantity == 10 && lot.sale == 15)
        #expect(lot.tierPrices == [.init(quantity: 50, price: 0.11), .init(quantity: 100, price: 0.1), .init(quantity: 500, price: 0.09)])
        #expect(lot.customWeight == 2.5 && lot.cost == 0.05)
        #expect(inventory.lots[1].stockroom == .b && inventory.lots[1].retain && inventory.lots[1].reserved == "someBuyer")
        #expect(inventory.lots[2].subCondition == .complete && inventory.lots[3].subCondition == .sealed)

        // Unknown color 9999 keeps its id; the item resolved.
        let badColor = inventory.lots[5]
        #expect(badColor.item?.id == "3001" && badColor.color == nil && badColor.colorID == 9999)
    }

    /// BrickLink XML import → .bsx matches what the desktop app wrote for the same file.
    @Test func brickLinkXMLImportMatchesDesktop() async throws {
        let (db, _) = try await Fixture.catalog.value
        let result = try BrickLink.importXML(try fixture("input.xml"), catalog: db)
        #expect(result.report.invalidLotCount == 2)
        #expect(result.currencyCode == "USD")
        // The purpose attribute is BrickStore Swift's only addition (the desktop app ignores it).
        let written = text(result.inventory.bsxData(changelogID: fixtureChangelogID)).replacing(" Purpose=\"Store\"", with: "")
        #expect(inventoryPart(written) == inventoryPart(text(try fixture("imported.bsx"))))
    }

    @Test func massUploadExportMatchesDesktop() async throws {
        let (db, _) = try await Fixture.catalog.value
        let inventory = try BrickLink.Inventory(bsx: try fixture("imported.bsx"), catalog: db)
        #expect(inventory.lots.brickLinkXML(catalog: db) == text(try fixture("imported-export.xml")))

        // and BrickStore's export reads back to the same lots
        let reimported = try BrickLink.importXML(try fixture("imported-export.xml"), catalog: db)
        let exported = inventory.lots.filter { !$0.isIncomplete }
        #expect(reimported.lots.count == exported.count)
        for (a, b) in zip(reimported.lots, exported) {
            var b = b
            b.lotID = 0 // not part of a mass upload
            #expect(a.hasSameContent(as: b))
        }
    }

    @Test func differenceBaseAndMassUpdate() async throws {
        let (db, _) = try await Fixture.catalog.value
        let inventory = try BrickLink.Inventory(bsx: try fixture("edited.bsx"), catalog: db)
        #expect(inventory.changedLots.map(\.itemID) == ["3001", "3001", "75192-1"])
        let base = inventory.differenceBase(for: inventory.lots[0])
        #expect(base.quantity == 120 && base.price == 0.125 && base.customWeight == 2.5)
        #expect(base.comments == "Größe & Farbe <b>bold</b> 🧱")

        // The excluded set isn't sent; the lot added in the desktop app has no changes.
        #expect(inventory.brickLinkUpdateXML(catalog: db) == """
            <INVENTORY><ITEM><LOTID>123456789</LOTID><QTY>-20</QTY><PRICE>0.150</PRICE>\
            <DESCRIPTION>changed</DESCRIPTION></ITEM><ITEM><LOTID>0</LOTID><CONDITION>N</CONDITION>\
            <RETAIN>N</RETAIN><STOCKROOM>N</STOCKROOM></ITEM></INVENTORY>
            """)

        var sold = inventory
        sold.lots[0].quantity = 0
        sold.lots[0].tierPrices[2].price = 0.08
        #expect(sold.brickLinkUpdateXML(catalog: db).hasPrefix("""
            <INVENTORY><ITEM><LOTID>123456789</LOTID><DELETE/><PRICE>0.150</PRICE><DESCRIPTION>changed</DESCRIPTION>\
            <TQ1>50</TQ1><TP1>0.110</TP1><TQ2>100</TQ2><TP2>0.100</TP2><TQ3>500</TQ3><TP3>0.080</TP3></ITEM>
            """))
    }

    @Test func handWrittenFileMatchesDesktopResave() async throws {
        let (db, _) = try await Fixture.catalog.value
        let inventory = try BrickLink.Inventory(bsx: try fixture("eur-markers.bsx"), catalog: db)
        #expect(inventory.currencyCode == "EUR" && !inventory.isLegacyCurrency)
        #expect(inventory.lots[0].markerColor == BrickLink.RGBA(red: 255, green: 128, blue: 0, alpha: 255))
        let written = text(inventory.bsxData(changelogID: fixtureChangelogID))
        #expect(inventoryPart(written) == inventoryPart(text(try fixture("eur-markers-qt.bsx"))))
        #expect(written.hasSuffix(" <GuiState Application=\"BrickStore\" Version=\"2\"/>\n</BrickStoreXML>\n"))
    }

    @Test func legacyBrickStockFile() async throws {
        let (db, _) = try await Fixture.catalog.value
        var report = BrickLink.ParseReport()
        let inventory = try BrickLink.Inventory(bsx: try fixture("legacy-brickstock.bsx"), catalog: db, report: &report)
        #expect(inventory.isLegacyCurrency && inventory.currencyCode == "USD")
        #expect(report.fixedLotCount == 1 && report.invalidLotCount == 0)

        // Renumbered item and merged color, via changelog entries after id 8000.
        let lot = inventory.lots[0]
        #expect(lot.item?.id == "bb0975" && lot.color?.id == 65)
        #expect(lot.status == .exclude && lot.retain && lot.stockroom == .a)
        let base = inventory.differenceBase(for: lot)
        #expect(base.quantity == 8 && base.price == 1.5)

        // BrickStore never resets OrigQty/OrigPrice between items, so it gives the second lot the
        // first one's base (see legacy-usd-qt.bsx). We read them per item.
        #expect(inventory.differenceBase(for: inventory.lots[1]).hasSameContent(as: inventory.lots[1]))
        #expect(inventory.lots[1].customWeight == 2.5)

        // Foreign GuiState survives; the trailing garbage after the root is ignored.
        let written = text(inventory.bsxData(changelogID: db.latestChangelogID))
        #expect(written.contains("""
             <GuiState Application="OtherApp" Version="7">
              <Foo bar="1">text</Foo>
             </GuiState>
            """))
        #expect(written.contains("<Inventory Currency=\"USD\" BrickLinkChangelogId=\"\(db.latestChangelogID)\">"))
    }

    @Test func storeAndOrderSources() async throws {
        let (db, _) = try await Fixture.catalog.value
        let store = Data("""
            <INVENTORY><ITEM><ITEMID>3001</ITEMID><ITEMTYPE>P</ITEMTYPE><COLOR>5</COLOR><QTY>1</QTY>\
            <BASECURRENCYCODE>CAD</BASECURRENCYCODE><DATEADDED>3/5/2024</DATEADDED></ITEM></INVENTORY>
            """.utf8)
        let s = try BrickLink.importXML(store, source: .store, catalog: db)
        #expect(s.currencyCode == "CAD" && s.lots[0].dateAdded != nil)

        let order = Data("""
            <ORDER><ITEM><ITEMID>3001</ITEMID><ITEMTYPE>P</ITEMTYPE><COLOR>5</COLOR><QTY>1,752</QTY>\
            <ORDERBATCH>2</ORDERBATCH><MAXPRICE>9</MAXPRICE></ITEM></ORDER>
            """.utf8)
        let o = try BrickLink.importXML(order, source: .order, catalog: db)
        #expect(o.lots[0].quantity == 1752 && o.lots[0].markerText == "2" && o.lots[0].price == 0)

        let mixed = Data("""
            <INVENTORY><ITEM><BASECURRENCYCODE>CAD</BASECURRENCYCODE></ITEM><ITEM><BASECURRENCYCODE>EUR</BASECURRENCYCODE></ITEM></INVENTORY>
            """.utf8)
        #expect(throws: BrickLink.InventoryFormatError.self) { try BrickLink.importXML(mixed, catalog: db) }
    }

    @Test func retiredIDsFollowTheChangelogWithoutAChangelogID() async throws {
        let (db, _) = try await Fixture.catalog.value
        // BrickLink dropped the "b" from these in 2024; a file written since (or a copy with a fresh
        // modification date) still has to resolve them.
        for (old, new) in [("3069b", "3069"), ("3068b", "3068"), ("3070b", "3070"), ("3062b", "3062")] {
            var lot = BrickLink.Lot()
            var incomplete = BrickLink.Incomplete()
            incomplete.itemID = old
            incomplete.itemTypeID = "P"
            incomplete.colorID = 11
            lot.incomplete = incomplete
            #expect(db.resolve(&lot, creationDate: .now) == .changelog)
            #expect(lot.item?.id == new && lot.incomplete == nil)
        }

        // An id that still exists is never renamed by an entry older than the file.
        let entry = try #require(db.itemChangelog.first { e in
            e.fromItemTypeAndID != e.toItemTypeAndID && e.fromItemTypeAndID.count > 1
                && db.item(typeID: e.fromItemTypeAndID.first!, id: String(e.fromItemTypeAndID.dropFirst())) != nil
        })
        var lot = BrickLink.Lot()
        var incomplete = BrickLink.Incomplete()
        incomplete.itemTypeID = entry.fromItemTypeAndID.first!
        incomplete.itemID = String(entry.fromItemTypeAndID.dropFirst())
        lot.incomplete = incomplete
        #expect(db.resolve(&lot, creationDate: .now) == .direct)
        #expect(lot.item?.itemTypeAndID == entry.fromItemTypeAndID)
    }

    @Test func changelogIsSortedForBinarySearch() async throws {
        let (db, _) = try await Fixture.catalog.value
        let log = db.itemChangelog
        #expect(zip(log, log.dropFirst()).allSatisfy { a, b in
            a.fromItemTypeAndID.utf8.lexicographicallyPrecedes(b.fromItemTypeAndID.utf8)
                || (a.fromItemTypeAndID == b.fromItemTypeAndID && a.id < b.id)
        })
    }

    @Test func wantedListAndInventoryRequestXML() async throws {
        let (db, _) = try await Fixture.catalog.value
        var lots = try BrickLink.Inventory(bsx: try fixture("edited.bsx"), catalog: db).lots
        lots.removeSubrange(1 ... 6) // keep a plain lot and the extra one
        lots[0].remarks = "<b>"
        #expect(lots.wantedListXML(wantedListID: "12") == """
            <INVENTORY><ITEM><ITEMID>3001</ITEMID><ITEMTYPE>P</ITEMTYPE><COLOR>5</COLOR><MINQTY>100</MINQTY>\
            <MAXPRICE>0.150</MAXPRICE><REMARKS>&amp;lt;b&amp;gt;</REMARKS><CONDITION>N</CONDITION>\
            <WANTEDLISTID>12</WANTEDLISTID></ITEM><ITEM><ITEMID>3020</ITEMID><ITEMTYPE>P</ITEMTYPE><COLOR>7</COLOR>\
            <MINQTY>8</MINQTY><MAXPRICE>0.200</MAXPRICE><REMARKS>new lot</REMARKS><CONDITION>N</CONDITION>\
            <WANTEDLISTID>12</WANTEDLISTID></ITEM></INVENTORY>
            """)
        #expect(lots.inventoryRequestXML() == """
            <INVENTORY><ITEM><ITEMID>3001</ITEMID><ITEMTYPE>P</ITEMTYPE><COLOR>5</COLOR><QTY>100</QTY></ITEM>\
            <ITEM><ITEMID>3020</ITEMID><ITEMTYPE>P</ITEMTYPE><COLOR>7</COLOR><QTY>8</QTY><EXTRA>Y</EXTRA></ITEM></INVENTORY>
            """)
    }
}

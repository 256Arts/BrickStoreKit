import Foundation
import Testing
@testable import BrickStoreKit

private func lot(_ id: String, name: String, color: String = "Blue", quantity: Int = 1, price: Double = 0,
                 condition: BrickLink.Condition = .new, status: BrickLink.Status = .include) -> BrickLink.Lot {
    var lot = BrickLink.Lot()
    var incomplete = BrickLink.Incomplete()
    incomplete.itemID = id
    incomplete.itemName = name
    incomplete.colorName = color
    lot.incomplete = incomplete
    lot.quantity = quantity
    lot.price = price
    lot.condition = condition
    lot.status = status
    return lot
}

private let inventory = BrickLink.Inventory(lots: [
    lot("3001", name: "Brick 2 x 4", color: "Blue", quantity: 10, price: 0.25),
    lot("3003", name: "Brick 2 x 2", color: "Red", quantity: 4, price: 0.1, condition: .used),
    lot("3023", name: "Plate 1 x 2", color: "Light Bluish Gray", quantity: 0, price: 1.5, status: .extra),
    lot("973pb001", name: "Torso", color: "White", quantity: 1, price: 2, status: .exclude),
])

private func ids(_ query: String) -> [String] {
    inventory.rows(matching: BrickLink.Filter.parse(query)).map(\.lot.itemID)
}

@Suite struct WordPrefixTests {
    @Test func matchesFromTheStartOfWords() {
        #expect("Glow In Dark White".containsWordPrefix("whi"))
        #expect("Glow In Dark White".containsWordPrefix("dark wh"))
        #expect(!"White".containsWordPrefix("te"))
        #expect(!"Item".containsWordPrefix("te"))
        #expect(!"11.1".containsWordPrefix("1.1"))
        #expect("Shelf 1.1".containsWordPrefix("1.1"))
        #expect("B-11.1".containsWordPrefix("11"))
        #expect("3001pb01".containsWordPrefix("pb01"))
        #expect("Crème".containsWordPrefix("creme"))
        #expect("a(b)".containsWordPrefix("(b"))
    }

    @Test func catalogBytesUseTheSameRule() {
        func contains(_ text: String, _ term: String) -> Bool {
            let text = Array(text.utf8), term = Array(term.utf8)
            return text.withUnsafeBufferPointer { t in
                term.withUnsafeBytes { WordSearch.contains(t.baseAddress!, length: t.count, term: $0) }
            }
        }
        #expect(contains("glow in dark white", "whi"))
        #expect(!contains("white item", "te"))
        #expect(!contains("11.1", "1.1"))
        #expect(contains("x 11.1 1.1", "1.1"))
        #expect(contains("3001pb01", "pb01"))
    }

    @Test func filterUsesWordPrefixes() {
        #expect(ids("whi") == ["973pb001"])
        #expect(ids("te").isEmpty)
        #expect(ids("late").isEmpty)
        #expect(ids("pla") == ["3023"])
    }
}

@Suite struct FilterParserTests {
    typealias Filter = BrickLink.Filter

    @Test func plainWordsAreJoinedWithAnd() {
        #expect(Filter.parse("brick") == [Filter(expression: "brick")])
        #expect(Filter.parse("brick blue") == [Filter(expression: "brick"), Filter(expression: "blue")])
        #expect(ids("brick") == ["3001", "3003"])
        #expect(ids("brick blue") == ["3001"])
    }

    @Test func naturalLanguage() {
        #expect(Filter.parse("color is blue or quantity less than 5") == [
            Filter(field: .color, comparison: .is, expression: "blue", combination: .or),
            Filter(field: .quantity, comparison: .less, expression: "5"),
        ])
        // Multi-word field names and comparisons need no quotes.
        #expect(Filter.parse("item id does not start with 30") == [
            Filter(field: .itemID, comparison: .doesNotStartWith, expression: "30"),
        ])
        #expect(Filter.parse(#""Item ID" ^ "30""#) == [Filter(field: .itemID, comparison: .startsWith, expression: "30")])
    }

    @Test func shorthand() {
        #expect(Filter.parse("color:blue") == [Filter(field: .color, expression: "blue")])
        #expect(Filter.parse("color: blue") == [Filter(field: .color, expression: "blue")])
        #expect(Filter.parse("qty>=5") == [Filter(field: .quantity, comparison: .greaterEqual, expression: "5")])
        #expect(Filter.parse("quantity >5") == [Filter(field: .quantity, comparison: .greater, expression: "5")])
        #expect(Filter.parse("itemid:3001 || price<1") == [
            Filter(field: .itemID, expression: "3001", combination: .or),
            Filter(field: .price, comparison: .less, expression: "1"),
        ])
    }

    @Test func incompleteTermsDontFilter() {
        #expect(Filter.parse("").isEmpty)
        #expect(Filter.parse("color").isEmpty)
        #expect(Filter.parse("color is").isEmpty)
        #expect(Filter.parse("color:").isEmpty)
        #expect(Filter.parse(#"remarks is """#) == [Filter(field: .remarks, comparison: .is, expression: "")])
    }

    @Test func labels() {
        #expect(Filter(field: .color, comparison: .is, expression: "Light Gray").label == #"Color is "Light Gray""#)
        #expect(Filter(field: .quantity, comparison: .greaterEqual, expression: "5").label == "Quantity >= 5")
        #expect(Filter(expression: "brick").label == "brick")
    }

    @Test func fieldSuggestions() {
        #expect(Filter.fieldSuggestions(for: "co") == [.condition, .color, .cost, .comments])
        #expect(Filter.fieldSuggestions(for: "tierq").count == 3)
        #expect(Filter.fieldSuggestions(for: "").isEmpty)
    }
}

@Suite struct FilterMatchingTests {
    @Test func numbers() {
        #expect(ids("quantity > 3") == ["3001", "3003"])
        #expect(ids("qty=0") == ["3023"])
        #expect(ids("price <= 0.25") == ["3001", "3003"])
        // Integer fields don't compare against fractions.
        #expect(ids("quantity < 2.5").isEmpty)
    }

    @Test func enumerations() {
        #expect(ids("condition is used") == ["3003"])
        #expect(ids("status is extra") == ["3023"])
        #expect(ids("status:exclude") == ["973pb001"])
        #expect(ids("status is not include") == ["3023", "973pb001"])
    }

    @Test func textComparisons() {
        #expect(ids("color ^ light") == ["3023"])
        #expect(ids("description $ 2") == ["3003", "3023"])
        #expect(ids("color !~ blu") == ["3003", "973pb001"])
        #expect(ids("color is red") == ["3003"])
    }

    @Test func wildcardsMatchTheWholeText() {
        #expect(ids("id:973*") == ["973pb001"])
        #expect(ids("id:30?3") == ["3003", "3023"])
        #expect(ids("id:30[!0]3") == ["3023"])
        #expect(ids("id:97*1") == ["973pb001"])
        #expect(ids("id:97*0").isEmpty)
    }

    @Test func plainTextSearchesNameIDColorAndNotes() {
        #expect(ids("3003") == ["3003"])
        #expect(ids("gray") == ["3023"])
        // Quantities, prices and statuses only match with a field (or "any:").
        #expect(ids("10").isEmpty)
        #expect(ids("exclude").isEmpty)
        #expect(ids("any:exclude") == ["973pb001"])
        #expect(BrickLink.Filter.parse("any:10") == [BrickLink.Filter(matchesAnyField: true, expression: "10")])
        #expect(BrickLink.Filter.parse("any:10")[0].label == "Any contains 10")
    }

    @Test func combinationsEvaluateLeftToRight() {
        #expect(ids("color:red or color:white") == ["3003", "973pb001"])
        #expect(ids("brick and color:red or color:white") == ["3003", "973pb001"])
    }
}

@Suite struct InventoryRowTests {
    @Test func sortingByField() {
        let rows = inventory.rows()
        #expect(rows.sorted(using: BrickLink.LotComparator(.quantity)).map(\.lot.itemID) == ["3023", "973pb001", "3003", "3001"])
        #expect(rows.sorted(using: BrickLink.LotComparator(.itemID, order: .reverse)).map(\.lot.itemID)
            == ["3023", "3003", "3001", "973pb001"])
        #expect(rows.sorted(using: BrickLink.LotComparator(.status)).map(\.lot.status) == [.include, .include, .exclude, .extra])
        #expect(rows.map(\.index) == [0, 1, 2, 3])
    }

    @Test func differenceBase() {
        var changed = inventory
        changed.lots[0].quantity = 12
        changed.lots.append(lot("3004", name: "Brick 1 x 2"))
        let rows = changed.rows()
        #expect(rows.map(\.isChanged) == [true, false, false, false, false])
        #expect(rows[4].base == nil)
        #expect(BrickLink.LotField.quantityDiff.number(rows[0]) == 2)
        #expect(BrickLink.LotField.quantityOrig.number(rows[0]) == 10)

        var lot = rows[0].lot
        BrickLink.LotField.quantityDiff.setNumber(-3, on: &lot, base: rows[0].base)
        #expect(lot.quantity == 7)
    }

    @Test func statistics() {
        let stats = BrickLink.Inventory.Statistics(lots: inventory.lots)
        #expect(stats.lots == 3)
        #expect(stats.items == 14)
        #expect(abs(stats.value - 2.9) < 0.0001)
        #expect(stats.isWeightMissing)
        #expect(stats.incomplete == 3)
        #expect(BrickLink.Inventory.Statistics(lots: inventory.lots, ignoreExcluded: false).lots == 4)
    }
}

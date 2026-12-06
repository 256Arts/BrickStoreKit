import Compression
import CryptoKit
import Foundation
import Testing
@testable import BrickStoreKit

/// The real database (~64 MB unpacked) is downloaded once into the caches directory, never the repo.
/// Set `BRICKSTORE_DATABASE` to an already decompressed file to skip the download.
enum Fixture {
    static let database: Task<(BrickLink.Database, URL), any Error> = Task {
        let url: URL
        if let path = ProcessInfo.processInfo.environment["BRICKSTORE_DATABASE"] {
            url = URL(filePath: path)
        } else {
            let dir = URL.cachesDirectory.appending(path: "BrickStoreKitTests")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            url = dir.appending(path: BrickLink.Database.fileName)
            let age = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                .map { -$0.timeIntervalSinceNow } ?? .infinity
            if age > 86_400 {
                let result = try await BrickLink.Database.update(at: url)
                print("Database update: \(result)")
            }
        }
        return (try BrickLink.Database(contentsOf: url), url)
    }
}

@Suite struct RealDatabaseTests {
    @Test func loadTimeAndMemory() async throws {
        let (_, url) = try await Fixture.database.value
        // Re-read to measure a load in isolation (the fixture load may include a download).
        let before = physicalFootprint()
        let clock = ContinuousClock()
        var db: BrickLink.Database?
        let elapsed = try clock.measure { db = try BrickLink.Database(contentsOf: url) }
        let after = physicalFootprint()
        let items = db!.items.count
        print("""
            Loaded \(url.lastPathComponent): \(elapsed) — footprint +\((after - before) / 1_048_576) MB \
            (item index \(items * MemoryLayout<BrickLink.ItemRecord>.stride / 1024) KB for \(items) items)
            """)
        #if !DEBUG // debug builds are ~50x slower; run `swift test -c release` for the budget
        #expect(elapsed < .milliseconds(250))
        #endif
    }

    @Test func contents() async throws {
        let (db, _) = try await Fixture.database.value
        print("""
            Generated \(db.generationDate), changelog id \(db.latestChangelogID): \
            \(db.itemChangelog.count) item / \(db.colorChangelog.count) color changes, \
            \(db.relationships.count) relationships / \(db.relationshipMatches.count) matches, \
            \(db.itemTypes.count) types, \(db.categories.count) categories, \(db.colors.count) colors, \
            \(db.ldrawExtraColors.count) LDraw colors, \(db.items.count) items, \(db.apiKeys.count) API keys, \
            quirks \(db.apiQuirks.map(\.rawValue).sorted())
            """)

        #expect(db.generationDate > Date(timeIntervalSince1970: 1_700_000_000))
        #expect(db.generationDate < .now.addingTimeInterval(86_400))
        #expect(db.colors.count > 200)
        #expect(db.categories.count > 1_000)
        #expect(Set(db.itemTypes.map(\.id)).isSuperset(of: ["P", "S", "M", "B", "G", "C", "I", "O"]))
        #expect(db.items.count > 100_000)
        #expect(!db.itemChangelog.isEmpty && !db.colorChangelog.isEmpty)
        #expect(!db.relationships.isEmpty && !db.relationshipMatches.isEmpty)
        #expect(!db.apiKeys.isEmpty)
        #expect(db.apiKeys.values.allSatisfy { $0.allSatisfy(\.isASCII) })
    }

    @Test func colorsAndCategories() async throws {
        let (db, _) = try await Fixture.database.value
        let black = try #require(db.color(id: 11))
        #expect(black.name == "Black")
        #expect(black.rgb.map { Int($0.red) + Int($0.green) + Int($0.blue) } ?? 999 < 150) // #2E2E2E
        #expect(black.type.contains(.solid))
        #expect(black.ldrawID == 0)
        #expect(db.color(ldrawID: 0)?.id == 11)
        #expect(db.colors.allSatisfy { $0.index == db.colors.firstIndex(of: $0) })
        #expect(zip(db.colors, db.colors.dropFirst()).allSatisfy { $0.id < $1.id })
        #expect(db.color(id: 0)?.name == "(Not Applicable)")
        #expect(db.colors.contains { $0.type.contains(.transparent) })
        #expect(db.category(id: 5)?.name == "Brick")
        #expect(zip(db.categories, db.categories.dropFirst()).allSatisfy { $0.id < $1.id })
    }

    @Test func itemsAreSortedAndFindable() async throws {
        let (db, _) = try await Fixture.database.value
        let items = db.items
        for (a, b) in zip(items, items.dropFirst()) {
            let ka = (a.itemType!.code, Array(a.id.utf8)), kb = (b.itemType!.code, Array(b.id.utf8))
            #expect(ka.0 < kb.0 || (ka.0 == kb.0 && ka.1.lexicographicallyPrecedes(kb.1)), "\(a.itemTypeAndID) !< \(b.itemTypeAndID)")
        }
        for item in items where item.index % 97 == 0 {
            #expect(db.item(typeID: item.itemTypeID!, id: item.id) == item)
        }
        #expect(db.item(typeID: "P", id: "not-a-real-part") == nil)
        #expect(db.item(typeID: "Z", id: "3001") == nil)
    }

    @Test func brick2x4() async throws {
        let (db, _) = try await Fixture.database.value
        let brick = try #require(db.item(typeID: "P", id: "3001"))
        #expect(brick.name == "Brick 2 x 4")
        #expect(brick.itemTypeAndID == "P3001")
        #expect(brick.category?.name == "Brick")
        #expect(brick.weight > 1 && brick.weight < 4)
        #expect(brick.yearReleased == 1976) // BrickLink files older molds under 3001old
        #expect(brick.knownColors.count > 50)
        #expect(brick.knownColors.contains { $0.id == 11 })
        let appears = brick.appearsIn()
        #expect(appears.count > 20)
        #expect(appears.allSatisfy { a in a.entries.allSatisfy { db.items[$0.itemIndex].itemType?.hasInventories == true } })
        #expect(brick.appearsIn(colorIndex: db.color(id: 11)!.index).count == 1)
        if let pcc = brick.pccs.first {
            #expect(brick.color(forPCC: pcc.code)?.index == pcc.colorIndex)
        }
        #expect(!brick.hasInventory)
    }

    /// An end year that's the catalog's own year means still in production.
    @Test func productionYears() async throws {
        let (db, _) = try await Fixture.database.value
        let brick = try #require(db.item(typeID: "P", id: "3001"))
        #expect(brick.isInProduction)
        #expect(brick.yearsText == "1976+")
        #expect(brick.discontinuedDate() == nil)
        #expect(brick.forecastReleaseDate == nil)
        let set = try #require(db.item(typeID: "S", id: "6020-1")) // Magic Shop, 1993
        #expect(set.yearsText == "1993")
        #expect(set.discontinuedDate() == Calendar.current.date(from: DateComponents(year: 1995, month: 1, day: 1)))
    }

    @Test func setInventory() async throws {
        let (db, _) = try await Fixture.database.value
        let set = try #require(db.item(typeID: "S", id: "6020-1")) // Magic Shop, 1993
        #expect(set.yearReleased == 1993)
        #expect(set.hasInventory)
        let parts = set.consistsOf
        #expect(parts.count >= 30)
        #expect(parts.allSatisfy { $0.quantity > 0 && $0.itemIndex < db.items.count })
        #expect(parts.contains { db.items[$0.itemIndex].itemTypeID == "M" })
    }

    @Test func dimensionsAndRelationships() async throws {
        let (db, _) = try await Fixture.database.value
        let plate = try #require(db.item(typeID: "P", id: "3020")) // Plate 2 x 4
        let dims = try #require(plate.dimensions.first)
        #expect(Set([dims.x, dims.y]) == [2, 4])
        #expect(String(Array(plate.name.utf16)[dims.offset ..< dims.offset + dims.length].map { Character(Unicode.Scalar($0)!) }) == "2 x 4")

        let match = try #require(db.relationshipMatches.first)
        #expect(db.relationship(id: match.relationshipID) != nil)
        let member = db.items[Int(try #require(match.itemIndexes.first))]
        #expect(member.relationshipMatches.contains { $0.id == match.id })
        #expect(db.items.contains { !$0.alternateIDs.isEmpty })
    }

    @Test func changelog() async throws {
        let (db, _) = try await Fixture.database.value
        let entry = try #require(db.itemChangelog.last)
        #expect(entry.fromItemTypeID != nil && entry.toItemTypeID != nil)
        #expect(entry.date > Date(timeIntervalSince1970: 1_000_000_000))
        #expect(db.itemChanges(fromItemTypeAndID: entry.fromItemTypeAndID).contains(entry))
        #expect(db.colorChangelog.allSatisfy { $0.date > Date(timeIntervalSince1970: 1_000_000_000) })
    }
}

@Suite struct DatabaseFormatTests {
    let dir: URL = {
        let d = FileManager.default.temporaryDirectory.appending(path: "BrickStoreKitTests-\(UUID())")
        try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    @Test func rejectsWrongMagic() throws {
        let url = dir.appending(path: "bad")
        try Data(repeating: 0x41, count: 64).write(to: url)
        #expect { try BrickLink.Database(contentsOf: url) } throws: { "\($0)".contains("magic") }
    }

    @Test func rejectsTruncatedFile() async throws {
        let (_, source) = try await Fixture.database.value
        let url = dir.appending(path: "truncated")
        let handle = try FileHandle(forReadingFrom: source)
        try handle.read(upToCount: 4_000_000)!.write(to: url)
        #expect(throws: BrickLink.DatabaseError.self) { try BrickLink.Database(contentsOf: url) }
    }

    @Test func decompressVerifiesChecksum() throws {
        let payload = Data((0 ..< 200_000).map { UInt8(truncatingIfNeeded: $0 * 7 / 3) })
        var compressed = Data()
        let filter = try OutputFilter(.compress, using: .lzma) { if let d = $0 { compressed.append(d) } }
        try filter.write(payload)
        try filter.finalize()

        let good = dir.appending(path: "good.lzma"), out = dir.appending(path: "out")
        try (Data(SHA512.hash(data: payload)) + compressed).write(to: good)
        try BrickLink.Database.decompress(from: good, to: out)
        #expect(try Data(contentsOf: out) == payload)

        let bad = dir.appending(path: "bad.lzma")
        try (Data(repeating: 0, count: 64) + compressed).write(to: bad)
        #expect(throws: BrickLink.DatabaseError.self) { try BrickLink.Database.decompress(from: bad, to: out) }
    }

    @Test func halfFloats() {
        #expect(halfToFloat(0x3c00) == 1)
        #expect(halfToFloat(0x4400) == 4)
        #expect(halfToFloat(0xc000) == -2)
        #expect(halfToFloat(0x3800) == 0.5)
        #expect(halfToFloat(0x0001) == 0x1p-24)
    }
}

func physicalFootprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

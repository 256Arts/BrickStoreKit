import Foundation

extension BrickLink.Item {
    /// The year the catalog was generated: an item last produced then may still be in production.
    var catalogYear: Int { Calendar.current.component(.year, from: database.generationDate) }

    /// Whether the item may still be produced: its last year is the catalog's own year.
    public var isInProduction: Bool {
        guard let last = yearLastProduced else { return false }
        return last >= catalogYear
    }

    /// "1999", "1999–2004", or "1999+" while it's still in production.
    public var yearsText: String? {
        guard let from = yearReleased else { return nil }
        if isInProduction { return "\(from)+" }
        let to = yearLastProduced ?? from
        return from == to ? String(from) : "\(from)–\(to)"
    }

    private static func firstOfYear(_ year: Int) -> Date? {
        Calendar.current.date(from: DateComponents(year: year, month: 1, day: 1))
    }

    /// A price forecast's release date: sets only. Other items' years span every set they were in, so the two-year
    /// shelf life a forecast estimates retirement from doesn't apply.
    public var forecastReleaseDate: Date? {
        guard itemTypeID == "S", let year = yearReleased else { return nil }
        return Self.firstOfYear(year)
    }

    /// When the item went out of production, if it has: the new year after its last year — unless that's the
    /// catalog's year (still in production). The catalog has no last year for sets (it's their release year), so
    /// theirs is LEGO's usual two-year shelf life, once that's over.
    public func discontinuedDate(now: Date = .now) -> Date? {
        if itemTypeID == "S" {
            guard let date = yearReleased.flatMap({ Self.firstOfYear($0 + 2) }), date <= now else { return nil }
            return date
        }
        guard !isInProduction, let last = yearLastProduced else { return nil }
        return Self.firstOfYear(last + 1)
    }
}

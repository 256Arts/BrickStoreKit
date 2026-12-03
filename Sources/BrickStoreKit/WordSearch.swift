import Foundation

/// Search matches from the start of words: "whi" finds "Glow In Dark White", "te" doesn't find "White"
/// or "Item", "1.1" doesn't find "11.1". Words start after anything that isn't a letter or digit, and
/// where letters and digits meet ("pb01" finds "3001pb01"). A query starting with punctuation matches anywhere.
extension String {
    public func containsWordPrefix(_ query: some StringProtocol) -> Bool {
        guard let first = query.first else { return true }
        let anywhere = !Self.isWordCharacter(first)
        var range = startIndex ..< endIndex
        while let match = self.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: range, locale: .current) {
            if anywhere || isWordStart(match.lowerBound) { return true }
            range = index(after: match.lowerBound) ..< endIndex
        }
        return false
    }

    private func isWordStart(_ i: Index) -> Bool {
        guard i > startIndex else { return true }
        let previous = self[index(before: i)], current = self[i]
        guard Self.isWordCharacter(previous) else { return true }
        return Self.isWordCharacter(current) && previous.isNumber != current.isNumber
    }

    private static func isWordCharacter(_ c: Character) -> Bool { c.isLetter || c.isNumber }
}

/// The same rule over folded UTF-8 (`CatalogIndex`): non-ASCII bytes count as letters.
enum WordSearch {
    static func contains(_ text: UnsafePointer<UInt8>, length: Int, term: UnsafeRawBufferPointer) -> Bool {
        guard let termBase = term.baseAddress, term.count > 0 else { return true }
        let anywhere = kind(term[0]) == .other
        var offset = 0
        while offset < length,
              let found = memmem(text + offset, length - offset, termBase, term.count) {
            let position = UnsafePointer(found.assumingMemoryBound(to: UInt8.self)) - text
            if anywhere || position == 0 { return true }
            let previous = kind(text[position - 1])
            if previous == .other || (previous != kind(text[position])) { return true }
            offset = position + 1
        }
        return false
    }

    private enum Kind { case letter, digit, other }

    private static func kind(_ c: UInt8) -> Kind {
        switch c {
        case 0x30 ... 0x39: .digit
        case 0x41 ... 0x5a, 0x61 ... 0x7a, 0x80...: .letter
        default: .other
        }
    }
}

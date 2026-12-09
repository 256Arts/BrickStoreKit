import Foundation

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var int: Int { Int(trimmed) ?? 0 }
    var uint32: UInt32 { UInt32(trimmed) ?? 0 }
    var double: Double { Double(trimmed) ?? 0 }
}

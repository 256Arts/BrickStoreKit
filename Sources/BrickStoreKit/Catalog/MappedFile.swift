import Foundation

/// A read-only memory map of a file. Its pages are clean and file-backed, so the OS can evict them
/// under memory pressure without counting them against the app's footprint.
final class MappedFile: @unchecked Sendable { // immutable after init
    let base: UnsafeRawPointer
    let count: Int

    init(url: URL) throws {
        let fd = open(url.path(percentEncoded: false), O_RDONLY)
        guard fd >= 0 else { throw BrickLink.DatabaseError.cannotOpen(url, errno: errno) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw BrickLink.DatabaseError.cannotOpen(url, errno: errno) }
        count = Int(st.st_size)
        guard count > 0, count < Int(UInt32.max) else { throw BrickLink.DatabaseError.corrupt("file size \(count) is out of range") }
        guard let ptr = mmap(nil, count, PROT_READ, MAP_PRIVATE, fd, 0), ptr != MAP_FAILED else {
            throw BrickLink.DatabaseError.cannotOpen(url, errno: errno)
        }
        base = UnsafeRawPointer(ptr)
        madvise(UnsafeMutableRawPointer(mutating: base), count, MADV_SEQUENTIAL) // the initial parse is one pass
    }

    deinit { munmap(UnsafeMutableRawPointer(mutating: base), count) }

    @inline(__always) func load<T: FixedWidthInteger>(_ offset: Int, as: T.Type = T.self) -> T {
        T(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: T.self))
    }

    /// Decodes a length-prefixed QString (UTF-16, byte count, `0xffffffff` = null) at `offset`.
    func utf16String(at offset: Int) -> String {
        let prefix = load(offset, as: UInt32.self)
        let bytes = prefix == .max ? 0 : Int(prefix)
        let units = bytes / 2
        guard units > 0 else { return "" }
        // Copy to aligned memory (strings may start at odd offsets) and transcode in one go; Apple
        // platforms are little-endian, like the file. ~20x faster than decoding unit by unit.
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: units) { buffer in
            memcpy(buffer.baseAddress!, base + offset + 4, units * 2)
            return String(decoding: buffer, as: UTF16.self)
        }
    }

    /// Decodes a length-prefixed byte string (`PooledArray<char8_t>` / `QByteArray`) at `offset`.
    func utf8String(at offset: Int) -> String {
        let count = load(offset, as: UInt32.self)
        guard count != .max, count > 0 else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: base + offset + 4, count: Int(count)), as: UTF8.self)
    }
}

/// Bounds-checked little-endian cursor over a `MappedFile`, the equivalent of BrickStore's
/// `QDataStream` (`Qt_5_11`, little endian, double precision floats).
struct ByteReader {
    let file: MappedFile
    var position: Int
    var limit: Int

    @inline(__always) mutating func ensure(_ n: Int) throws {
        guard n >= 0, position &+ n <= limit else {
            throw BrickLink.DatabaseError.corrupt("read of \(n) bytes past the end at position \(position)")
        }
    }

    @inline(__always) mutating func read<T: FixedWidthInteger>(_: T.Type = T.self) throws -> T {
        try ensure(MemoryLayout<T>.size)
        defer { position &+= MemoryLayout<T>.size }
        return file.load(position)
    }

    /// QDataStream writes `float` as a 64-bit double unless the precision is changed (BrickStore doesn't).
    mutating func float() throws -> Float { Float(Double(bitPattern: try read(UInt64.self))) }

    mutating func skip(_ n: Int) throws {
        try ensure(n)
        position &+= n
    }

    /// Skips a `PooledArray<T>`/`QByteArray`-style length-prefixed array, returning (offset of the
    /// length prefix, element count).
    @discardableResult
    mutating func skipArray(elementSize: Int, nullable: Bool = false) throws -> (offset: Int, count: Int) {
        let offset = position
        var count = Int(try read(UInt32.self))
        if nullable, count == Int(UInt32.max) { count = 0 }
        try skip(count * elementSize)
        return (offset, count)
    }

    /// Skips a QString (byte count, `0xffffffff` = null), returning the offset of the length prefix.
    @discardableResult
    mutating func skipUTF16String() throws -> Int {
        let offset = position
        let bytes = try read(UInt32.self)
        if bytes != .max {
            guard bytes % 2 == 0 else { throw BrickLink.DatabaseError.corrupt("odd UTF-16 byte count at position \(offset)") }
            try skip(Int(bytes))
        }
        return offset
    }

    mutating func utf16String() throws -> String { file.utf16String(at: try skipUTF16String()) }
    mutating func utf8String() throws -> String { file.utf8String(at: try skipArray(elementSize: 1, nullable: true).offset) }

    mutating func bytes() throws -> [UInt8] {
        let (offset, count) = try skipArray(elementSize: 1, nullable: true)
        return Array(UnsafeRawBufferPointer(start: file.base + offset + 4, count: count))
    }

    /// QColor (`Qt_5_11`): qint8 spec, then alpha, red, green, blue, pad as 16-bit values.
    mutating func color() throws -> BrickLink.RGBA? {
        let spec = try read(Int8.self)
        let a = try read(UInt16.self), r = try read(UInt16.self), g = try read(UInt16.self), b = try read(UInt16.self)
        _ = try read(UInt16.self)
        switch spec {
        case 1: // Rgb, 16 bits per channel
            return .init(red: UInt8(r >> 8), green: UInt8(g >> 8), blue: UInt8(b >> 8), alpha: UInt8(a >> 8))
        case 5: // ExtendedRgb: channels are qfloat16 bit patterns
            func c(_ v: UInt16) -> UInt8 { UInt8((min(max(halfToFloat(v), 0), 1) * 255).rounded()) }
            return .init(red: c(r), green: c(g), blue: c(b), alpha: c(a))
        default: // Invalid (0); BrickStore never writes Hsv/Cmyk/Hsl colors
            return nil
        }
    }
}

/// IEEE 754 half → Float without `Float16`, which is unavailable on x86_64 macOS.
func halfToFloat(_ h: UInt16) -> Float {
    let sign = UInt32(h & 0x8000) << 16
    let exp = Int(h >> 10) & 0x1f
    let mant = UInt32(h & 0x3ff)
    switch exp {
    case 0: // zero / subnormal
        let v = Float(mant) * 0x1p-24
        return sign != 0 ? -v : v
    case 0x1f:
        return Float(bitPattern: sign | 0x7f80_0000 | (mant << 13))
    default:
        return Float(bitPattern: sign | UInt32(exp + 112) << 23 | (mant << 13))
    }
}

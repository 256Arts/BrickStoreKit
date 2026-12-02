import Compression
import CryptoKit
import Foundation

extension BrickLink.Database {
    /// Where rgriebl/brickstore-database publishes the current database.
    public static let remoteURL = BrickStoreKit.databaseBaseURL.appending(path: "\(fileName).lzma")

    public enum UpdateResult: Sendable, Equatable {
        case updated
        case notModified
    }

    /// Downloads the latest database to `fileURL`: decompressed, checksum-verified, opened as a
    /// database (`validate`), and only then swapped in atomically. On any failure the existing file is
    /// untouched. Like BrickStore, validators are kept next to it (`<file>.etag`, `<file>.lastmodified`)
    /// so later calls are conditional; `force` (or a missing file) skips that.
    public static func update(
        at fileURL: URL,
        from remote: URL = remoteURL,
        force: Bool = false,
        session: URLSession = .shared,
        validate: @Sendable (URL) throws -> Void = { _ = try BrickLink.Database(contentsOf: $0) }
    ) async throws -> UpdateResult {
        let etagURL = fileURL.appendingPathExtension("etag")
        let modifiedURL = fileURL.appendingPathExtension("lastmodified")
        let fm = FileManager.default
        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var request = URLRequest(url: remote)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if !force, fm.fileExists(atPath: fileURL.path(percentEncoded: false)) {
            if let etag = try? String(contentsOf: etagURL, encoding: .utf8), !etag.isEmpty {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            if let modified = try? String(contentsOf: modifiedURL, encoding: .utf8), !modified.isEmpty {
                request.setValue(modified, forHTTPHeaderField: "If-Modified-Since")
            }
        }

        let (download, response) = try await session.download(for: request)
        defer { try? fm.removeItem(at: download) }
        let http = response as? HTTPURLResponse
        if http?.statusCode == 304 { return .notModified }
        guard http?.statusCode == 200 else { throw BrickLink.DatabaseError.download("HTTP \(http?.statusCode ?? 0)") }

        let partial = fileURL.deletingLastPathComponent().appending(path: ".\(fileURL.lastPathComponent).partial")
        defer { try? fm.removeItem(at: partial) }
        try? fm.removeItem(at: partial)
        try decompress(from: download, to: partial)
        try validate(partial)
        // Readers keep their mmap of the old inode, so swapping underneath them is safe.
        if fm.fileExists(atPath: fileURL.path(percentEncoded: false)) {
            _ = try fm.replaceItemAt(fileURL, withItemAt: partial)
        } else {
            try fm.moveItem(at: partial, to: fileURL)
        }

        for (header, url) in [("ETag", etagURL), ("Last-Modified", modifiedURL)] {
            if let value = http?.value(forHTTPHeaderField: header) {
                try? Data(value.utf8).write(to: url, options: .atomic)
            } else {
                try? fm.removeItem(at: url)
            }
        }
        return .updated
    }

    /// Unpacks a downloaded `database-vN.lzma`: a 64-byte SHA-512 of the *decompressed* database,
    /// then an LZMA-alone stream (not xz; Apple's `.lzma` decoder accepts both).
    static func decompress(from source: URL, to destination: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard let expected = try input.read(upToCount: SHA512.byteCount), expected.count == SHA512.byteCount else {
            throw BrickLink.DatabaseError.download("file too short")
        }

        FileManager.default.createFile(atPath: destination.path(percentEncoded: false), contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        var hash = SHA512()
        let filter = try OutputFilter(.decompress, using: .lzma, bufferCapacity: 1 << 20) { chunk in
            guard let chunk else { return }
            hash.update(data: chunk)
            try output.write(contentsOf: chunk)
        }
        do {
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try filter.write(chunk)
            }
            try filter.finalize()
        } catch let error as FilterError {
            throw BrickLink.DatabaseError.download("decompression failed (\(error))")
        }
        guard Data(hash.finalize()) == expected else { throw BrickLink.DatabaseError.checksumMismatch }
    }
}

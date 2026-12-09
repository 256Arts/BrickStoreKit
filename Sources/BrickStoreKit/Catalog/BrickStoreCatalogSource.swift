import BrickCore
import Compression
import CryptoKit
import Foundation

/// The catalog from BrickStore's published database (rgriebl/brickstore-database, GPL): downloaded, verified,
/// converted into a BrickKit catalog file, and its BrickLink API keys saved next to it (`apiKeys(forCatalogAt:)`).
public struct BrickStoreCatalogSource: BrickLink.CatalogSource {
    /// `…/releases/latest/download/database-v12.lzma`
    public static let remoteURL = BrickStoreKit.databaseBaseURL.appending(path: "\(BrickStoreDatabase.fileName).lzma")

    public let remote: URL

    public init(remote: URL = BrickStoreCatalogSource.remoteURL) {
        self.remote = remote
    }

    public func update(catalogAt fileURL: URL, force: Bool, session: URLSession) async throws -> BrickLink.CatalogUpdateResult {
        let directory = fileURL.deletingLastPathComponent()
        let download = ConditionalDownload(remote: remote, fileURL: fileURL)
        let result = try await download.run(force: force, session: session) { lzma in
            let fm = FileManager.default
            let database = directory.appending(path: ".\(BrickStoreDatabase.fileName).partial")
            let catalog = directory.appending(path: ".\(fileURL.lastPathComponent).partial")
            defer {
                try? fm.removeItem(at: database)
                try? fm.removeItem(at: catalog)
            }
            try? fm.removeItem(at: database)
            try Self.decompress(from: lzma, to: database)
            let keys = try BrickStoreDatabase.convert(database, to: catalog)
            try ConditionalDownload.replace(fileURL, with: catalog)
            try PropertyListEncoder().encode(keys).write(to: Self.apiKeysURL(forCatalogAt: fileURL), options: .atomic)
        }
        if result == .updated {
            // Before catalogs were converted, the database itself was kept here.
            for name in [BrickStoreDatabase.fileName, "\(BrickStoreDatabase.fileName).etag", "\(BrickStoreDatabase.fileName).lastmodified"] {
                try? FileManager.default.removeItem(at: directory.appending(path: name))
            }
        }
        return result
    }

    static func apiKeysURL(forCatalogAt fileURL: URL) -> URL {
        fileURL.deletingLastPathComponent().appending(path: "brickstore-api-keys.plist")
    }

    /// The BrickLink API keys that came with the installed catalog (`affiliate` for price guides).
    public static func apiKeys(forCatalogAt fileURL: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: apiKeysURL(forCatalogAt: fileURL)) else { return [:] }
        return (try? PropertyListDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    /// Unpacks a downloaded `database-vN.lzma`: a 64-byte SHA-512 of the *decompressed* database,
    /// then an LZMA-alone stream (not xz; Apple's `.lzma` decoder accepts both).
    static func decompress(from source: URL, to destination: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard let expected = try input.read(upToCount: SHA512.byteCount), expected.count == SHA512.byteCount else {
            throw BrickStoreDatabase.Error.download("file too short")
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
            throw BrickStoreDatabase.Error.download("decompression failed (\(error))")
        }
        guard Data(hash.finalize()) == expected else { throw BrickStoreDatabase.Error.checksumMismatch }
    }
}

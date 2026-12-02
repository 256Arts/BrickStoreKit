import CoreGraphics
import Foundation
import ImageIO

extension BrickLink {
    /// An item image as BrickLink serves it (`img.bricklink.com`), one per item and color.
    public struct Picture: Hashable, Sendable {
        /// Identifies a picture independently of any database instance, so cached pictures survive
        /// catalog updates.
        public struct Key: Hashable, Sendable, CustomStringConvertible {
            public var itemTypeID: Character
            public var itemID: String
            public var colorID: UInt32

            public init(itemTypeID: Character, itemID: String, colorID: UInt32) {
                self.itemTypeID = itemTypeID
                self.itemID = itemID
                self.colorID = colorID
            }

            /// Without a color, the item's default color is used (or color 0, "not applicable").
            public init?(item: Item, color: Color? = nil) {
                guard let typeID = item.itemTypeID else { return nil }
                let colorID = color?.id ?? item.defaultColor?.id ?? 0
                self.init(itemTypeID: typeID, itemID: item.id, colorID: colorID == Color.invalidID ? 0 : colorID)
            }

            /// `https://img.bricklink.com/ItemImage/PN/5/3001.png`
            public var url: URL {
                var allowed = CharacterSet.urlPathAllowed
                allowed.remove("/")
                let id = itemID.addingPercentEncoding(withAllowedCharacters: allowed) ?? itemID
                return URL(string: "https://img.bricklink.com/ItemImage/\(itemTypeID)N/\(colorID)/\(id).png")!
            }

            /// Disk cache id, as in the desktop app: `P3001@5`.
            var cacheID: String { "\(itemTypeID)\(itemID)@\(colorID)" }

            public var description: String { cacheID }
        }

        public let key: Key
        /// Encoded image (PNG, white background removed when downloaded); `nil` when BrickLink has no picture for this item and color.
        public let data: Data?
        /// When this picture was downloaded.
        public let lastUpdated: Date

        public init(key: Key, data: Data?, lastUpdated: Date) {
            self.key = key
            self.data = data
            self.lastUpdated = lastUpdated
        }

        public var exists: Bool { data != nil }

        /// Decodes the image. Callers that draw often should keep the result.
        public func makeImage() -> CGImage? {
            guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }

        /// The pixel size, read from the image header without decoding it.
        public var pixelSize: CGSize? {
            guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
            else { return nil }
            return CGSize(width: w, height: h)
        }

        /// Whether `data` holds an image ImageIO can decode (BrickLink sometimes serves HTML error pages with a 200).
        static func isImage(_ data: Data) -> Bool {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
            return CGImageSourceGetCount(source) > 0 && CGImageSourceGetType(source) != nil
        }
    }
}

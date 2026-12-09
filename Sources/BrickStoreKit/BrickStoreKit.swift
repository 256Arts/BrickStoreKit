@_exported import BrickCore
@_exported import BrickInventoryTools
import Foundation

/// Namespace for package-wide constants.
public enum BrickStoreKit {
    /// Where the prebuilt BrickLink catalog is published (rgriebl/brickstore-database).
    public static let databaseBaseURL = URL(string: "https://github.com/rgriebl/brickstore-database/releases/latest/download")!
}

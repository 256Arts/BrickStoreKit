import Foundation

extension BrickLink.WebPage {
    /// Where BrickLink hands out the BrickStore access token ("Renew Token", "Copy to Clipboard").
    public static let accessManagement = URL(string: "https://www.bricklink.com/v3/brickstore-access-management.page")!
}

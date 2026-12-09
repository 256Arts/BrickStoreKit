import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

@Test func databaseURLIsGitHubRelease() {
    #expect(BrickStoreKit.databaseBaseURL.host() == "github.com")
}

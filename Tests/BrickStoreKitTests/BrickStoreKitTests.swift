import Testing
@testable import BrickStoreKit

@Test func databaseURLIsGitHubRelease() {
    #expect(BrickStoreKit.databaseBaseURL.host() == "github.com")
}
